use anyhow::{bail, Context, Result};
use std::{ffi::OsStr, fs, io::Write, os::windows::ffi::OsStrExt, path::PathBuf};
use tao::event_loop::EventLoopProxy;
use tempfile::NamedTempFile;
use uuid::Uuid;
use windows_sys::Win32::{
    Foundation::{INVALID_HANDLE_VALUE, WAIT_OBJECT_0},
    Storage::FileSystem::{
        FindCloseChangeNotification, FindFirstChangeNotificationW, FindNextChangeNotification,
        FILE_NOTIFY_CHANGE_FILE_NAME,
    },
    System::Threading::{WaitForSingleObject, INFINITE},
    UI::WindowsAndMessaging::{AllowSetForegroundWindow, ASFW_ANY},
};

pub enum Command {
    Manager,
    Open(String),
}

pub fn command(args: &[String]) -> Result<Command> {
    match args {
        [] => Ok(Command::Manager),
        [flag, id] if flag == "--profile" => Ok(Command::Open(Uuid::parse_str(id)?.to_string())),
        _ => bail!("用法：KeyholeClient.exe [--profile <连接 ID>]"),
    }
}

pub struct Instance {
    _lock: fs::File,
    inbox: PathBuf,
}

impl Instance {
    pub fn acquire(request: &Command) -> Result<Option<Self>> {
        let root = PathBuf::from(std::env::var_os("LOCALAPPDATA").context("找不到本地应用目录")?)
            .join("KeyholeClient");
        let inbox = root.join("LaunchRequests");
        fs::create_dir_all(&inbox)?;
        let lock = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(root.join("client.lock"))?;
        match lock.try_lock() {
            Ok(()) => Ok(Some(Self { _lock: lock, inbox })),
            Err(std::fs::TryLockError::WouldBlock) => {
                let value = match request {
                    Command::Manager => "manager",
                    Command::Open(id) => id,
                };
                let mut message = NamedTempFile::new_in(&inbox)?;
                message.write_all(value.as_bytes())?;
                unsafe { AllowSetForegroundWindow(ASFW_ANY) };
                message.persist(inbox.join(format!("{}.request", Uuid::new_v4())))?;
                Ok(None)
            }
            Err(std::fs::TryLockError::Error(e)) => Err(e.into()),
        }
    }

    pub fn listen(&self, proxy: EventLoopProxy<crate::Event>) -> Result<()> {
        let wide: Vec<u16> = OsStr::new(&self.inbox)
            .encode_wide()
            .chain(Some(0))
            .collect();
        let notify =
            unsafe { FindFirstChangeNotificationW(wide.as_ptr(), 0, FILE_NOTIFY_CHANGE_FILE_NAME) };
        if notify == INVALID_HANDLE_VALUE {
            return Err(std::io::Error::last_os_error().into());
        }
        // A second process may have queued a launch between lock acquisition and subscribing.
        let _ = proxy.send_event(crate::Event::Activation);
        let handle = notify as usize;
        std::thread::spawn(move || unsafe {
            let notify = handle as _;
            while WaitForSingleObject(notify, INFINITE) == WAIT_OBJECT_0 {
                if FindNextChangeNotification(notify) == 0
                    || proxy.send_event(crate::Event::Activation).is_err()
                {
                    break;
                }
            }
            FindCloseChangeNotification(notify);
        });
        Ok(())
    }

    pub fn drain(&self) -> Result<Vec<Command>> {
        let mut requests = Vec::new();
        for entry in fs::read_dir(&self.inbox)? {
            let path = entry?.path();
            if path.extension() != Some(OsStr::new("request"))
                || path
                    .file_stem()
                    .and_then(OsStr::to_str)
                    .and_then(|s| Uuid::parse_str(s).ok())
                    .is_none()
            {
                continue;
            }
            if fs::metadata(&path)?.len() <= 36 {
                let text = fs::read_to_string(&path)?;
                if text == "manager" {
                    requests.push(Command::Manager);
                } else if let Ok(id) = Uuid::parse_str(&text) {
                    requests.push(Command::Open(id.to_string()));
                }
            }
            fs::remove_file(path)?;
        }
        Ok(requests)
    }
}
