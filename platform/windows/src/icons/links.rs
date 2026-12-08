use super::{read_bounded, write_atomic};
use crate::profiles::Profile;
use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{Read, Seek, Write},
    os::windows::{
        ffi::OsStringExt,
        fs::{MetadataExt, OpenOptionsExt},
        io::AsRawHandle,
    },
    path::{Path, PathBuf},
};
use tempfile::{Builder, NamedTempFile};
use windows::{
    core::{Interface, HSTRING},
    Win32::{
        Foundation::{HWND, PROPERTYKEY, RPC_E_CHANGED_MODE},
        Storage::EnhancedStorage::{
            PKEY_AppUserModel_ID, PKEY_AppUserModel_RelaunchCommand,
            PKEY_AppUserModel_RelaunchDisplayNameResource, PKEY_AppUserModel_RelaunchIconResource,
        },
        System::Com::{
            CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, IPersistFile,
            StructuredStorage::{PropVariantChangeType, PROPVARIANT, PVCHF_DEFAULT},
            CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED,
        },
        System::Variant::VT_LPWSTR,
        UI::Shell::{
            FOLDERID_Desktop, FOLDERID_Programs, IShellLinkW,
            PropertiesSystem::{IPropertyStore, SHGetPropertyStoreForWindow},
            SHChangeNotify, SHGetKnownFolderPath, ShellLink, KF_FLAG_DEFAULT, SHCNE_CREATE,
            SHCNE_DELETE, SHCNE_ID, SHCNE_UPDATEITEM, SHCNF_PATHW,
        },
    },
};
use windows_sys::Win32::{
    Foundation::GENERIC_READ,
    Storage::FileSystem::{
        FileDispositionInfo, SetFileInformationByHandle, DELETE, FILE_DISPOSITION_INFO,
        FILE_FLAG_OPEN_REPARSE_POINT, FILE_SHARE_READ,
    },
};

pub(super) fn app_id(p: &Profile) -> Result<String> {
    Ok(format!(
        "Keyhole.Client.{}",
        uuid::Uuid::parse_str(&p.id)?.simple()
    ))
}

fn set_text(store: &IPropertyStore, key: &PROPERTYKEY, text: &str) -> Result<()> {
    let src = PROPVARIANT::from(text);
    let mut value = PROPVARIANT::default();
    unsafe {
        PropVariantChangeType(&mut value, &src, PVCHF_DEFAULT, VT_LPWSTR)?;
        store.SetValue(key, &value)?;
    }
    Ok(())
}

pub(super) fn identify(hwnd: isize, p: &Profile, exe: &Path, icon: &Path) -> Result<()> {
    let _apartment = Apartment::enter()?;
    let store: IPropertyStore = unsafe { SHGetPropertyStoreForWindow(HWND(hwnd as _))? };
    let display = if p.name.starts_with('@') {
        format!("Keyhole · {}", p.name)
    } else {
        p.name.clone()
    };
    let result = (|| -> Result<()> {
        set_text(
            &store,
            &PKEY_AppUserModel_RelaunchCommand,
            &format!("\"{}\" --profile {}", exe.display(), p.id),
        )?;
        set_text(
            &store,
            &PKEY_AppUserModel_RelaunchDisplayNameResource,
            &display,
        )?;
        set_text(
            &store,
            &PKEY_AppUserModel_RelaunchIconResource,
            &format!("{},0", icon.display()),
        )?;
        set_text(&store, &PKEY_AppUserModel_ID, &app_id(p)?)
    })();
    if result.is_err() {
        clear_properties(&store);
    }
    result
}

fn clear_properties(store: &IPropertyStore) {
    let empty = PROPVARIANT::default();
    for key in [
        PKEY_AppUserModel_ID,
        PKEY_AppUserModel_RelaunchCommand,
        PKEY_AppUserModel_RelaunchIconResource,
        PKEY_AppUserModel_RelaunchDisplayNameResource,
    ] {
        unsafe {
            let _ = store.SetValue(&key, &empty);
        }
    }
}

pub(super) fn release(hwnd: isize) {
    if let Ok(_apartment) = Apartment::enter() {
        if let Ok(store) = unsafe { SHGetPropertyStoreForWindow::<IPropertyStore>(HWND(hwnd as _)) }
        {
            clear_properties(&store);
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Destination {
    Desktop,
    StartMenu,
}

impl Destination {
    pub(super) const ALL: [Self; 2] = [Self::Desktop, Self::StartMenu];

    pub(super) fn receipt(self, dir: &Path) -> PathBuf {
        dir.join(match self {
            Self::Desktop => "shortcut.json",
            Self::StartMenu => "start-menu-shortcut.json",
        })
    }

    pub(super) fn directory(self) -> Result<PathBuf> {
        let folder_id = match self {
            Self::Desktop => FOLDERID_Desktop,
            Self::StartMenu => FOLDERID_Programs,
        };
        let path: PathBuf = unsafe {
            let raw = SHGetKnownFolderPath(&folder_id, KF_FLAG_DEFAULT, None)?;
            let value = std::ffi::OsString::from_wide(raw.as_wide());
            CoTaskMemFree(Some(raw.as_ptr().cast()));
            value.into()
        };
        Ok(match self {
            Self::Desktop => path,
            Self::StartMenu => path.join("Keyhole"),
        })
    }

    fn usable(self, path: &Path, create: bool) -> Result<bool> {
        if self == Self::Desktop {
            return Ok(true);
        }
        if create {
            fs::create_dir_all(path)?;
        }
        match fs::symlink_metadata(path) {
            Ok(meta) => {
                ensure!(
                    meta.is_dir() && meta.file_attributes() & 0x400 == 0,
                    "开始菜单的 Keyhole 目录无效"
                );
                Ok(true)
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Err(e) => Err(e.into()),
        }
    }

    fn filename(self, title: &str, tag: &str) -> String {
        match self {
            Self::Desktop => format!("{title} - Keyhole{tag}.lnk"),
            Self::StartMenu => format!("{title}{tag}.lnk"),
        }
    }
}

struct Apartment(bool);

impl Apartment {
    fn enter() -> Result<Self> {
        let hr = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
        if hr == RPC_E_CHANGED_MODE {
            return Ok(Self(false));
        }
        hr.ok()?;
        Ok(Self(true))
    }
}

impl Drop for Apartment {
    fn drop(&mut self) {
        if self.0 {
            unsafe {
                CoUninitialize();
            }
        }
    }
}

fn create_link(file: &Path, p: &Profile, exe: &Path, icon: &Path) -> Result<()> {
    let _apartment = Apartment::enter()?;
    unsafe {
        let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
        link.SetPath(&HSTRING::from(exe.as_os_str()))?;
        link.SetArguments(&HSTRING::from(format!("--profile {}", p.id)))?;
        link.SetDescription(&HSTRING::from(format!("Keyhole · {}", p.name)))?;
        link.SetIconLocation(&HSTRING::from(icon.as_os_str()), 0)?;
        let store: IPropertyStore = link.cast()?;
        set_text(&store, &PKEY_AppUserModel_ID, &app_id(p)?)?;
        store.Commit()?;
        let persist: IPersistFile = link.cast()?;
        persist.Save(&HSTRING::from(file.as_os_str()), false)?;
    }
    Ok(())
}

// Save the original link bytes in the private cache. Deletion requires an unchanged file:
// a manually edited shortcut at the same name, or one replaced by the user, is retained.
#[derive(Serialize, Deserialize)]
struct Receipt {
    filename: String,
    bytes: Vec<u8>,
    #[serde(default)]
    title: String,
    #[serde(default)]
    executable: PathBuf,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    display_name: String,
    // Both complete on-disk states remain recognisable if an in-place update is interrupted.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    previous_bytes: Vec<u8>,
    // If Windows holds the previous filename open, remove the owned link on a later attempt.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    retiring: Option<Box<Receipt>>,
}

impl Receipt {
    fn load(dir: &Path, destination: Destination) -> Result<Option<Self>> {
        let file = destination.receipt(dir);
        if !file.try_exists()? {
            return Ok(None);
        }
        let bytes = read_bounded(&file, 2 * 1024 * 1024)?;
        let receipt: Receipt = serde_json::from_slice(&bytes)?;
        ensure!(
            receipt
                .retiring
                .as_ref()
                .is_none_or(|prior| prior.retiring.is_none()),
            "快捷方式待清记录无效"
        );
        Ok(Some(receipt))
    }

    fn target(&self, folder: &Path, destination: Destination, id: &str) -> Result<PathBuf> {
        let short = short_id(id)?;
        let expected = destination.filename(&self.title, "");
        let numbered_prefix = format!("{} ({short}", expected.trim_end_matches(".lnk"));
        let known_title = !self.title.is_empty()
            && (self.filename == expected
                || (self.filename.starts_with(&numbered_prefix)
                    && self.filename.ends_with(").lnk")));
        let legacy = destination == Destination::Desktop
            && (self.filename.ends_with(" - Keyhole.lnk")
                || (self.filename.contains(&format!(" - Keyhole ({short}"))
                    && self.filename.ends_with(").lnk"))
                || (self.filename.starts_with("Keyhole - ")
                    && self.filename.ends_with(&format!(" [{id}].lnk"))));
        ensure!(
            (known_title || legacy)
                && !self
                    .filename
                    .chars()
                    .any(|c| c.is_control() || "<>:\"/\\|?*".contains(c)),
            "快捷方式文件名无效"
        );
        Ok(folder.join(&self.filename))
    }

    fn owned_contents(&self, path: &Path) -> Result<Option<Vec<u8>>> {
        let meta = match fs::symlink_metadata(path) {
            Ok(meta) => meta,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e.into()),
        };
        if !meta.is_file() || meta.file_attributes() & 0x400 != 0 || meta.len() > 128 * 1024 {
            return Ok(None);
        }
        let contents = read_bounded(path, 128 * 1024)?;
        Ok(self.owns(&contents).then_some(contents))
    }

    fn owns(&self, contents: &[u8]) -> bool {
        if contents == self.bytes {
            return true;
        }
        if self.previous_bytes.is_empty() {
            return false;
        }
        // write_all overwrites bytes from offset zero; set_len trims the old tail afterwards.
        // Only a prefix of the recorded new image followed by the exact old suffix is recoverable.
        let prefix = contents
            .iter()
            .zip(&self.bytes)
            .take_while(|(actual, new)| actual == new)
            .count();
        if contents.len() == self.previous_bytes.len() {
            contents[prefix..] == self.previous_bytes[prefix..]
        } else {
            contents.len() > self.previous_bytes.len() && prefix == contents.len()
        }
    }

    fn remove_owned(&self, path: &Path) -> Result<()> {
        if self.owned_contents(path)?.is_none() {
            return Ok(());
        }
        let mut file = match fs::OpenOptions::new()
            .access_mode(GENERIC_READ | DELETE)
            .share_mode(FILE_SHARE_READ)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .open(path)
        {
            Ok(file) => file,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
        };
        let m = file.metadata()?;
        if !m.is_file() || m.file_attributes() & 0x400 != 0 || m.len() > 128 * 1024 {
            return Ok(());
        }
        let mut contents = Vec::new();
        file.read_to_end(&mut contents)?;
        if self.owns(&contents) {
            let disposition = FILE_DISPOSITION_INFO { DeleteFile: true };
            if unsafe {
                SetFileInformationByHandle(
                    file.as_raw_handle(),
                    FileDispositionInfo,
                    (&disposition as *const FILE_DISPOSITION_INFO).cast(),
                    std::mem::size_of_val(&disposition) as u32,
                )
            } == 0
            {
                return Err(std::io::Error::last_os_error().into());
            }
            drop(file);
            notify(path, SHCNE_DELETE);
        }
        Ok(())
    }

    fn finish_retirement(
        &mut self,
        p: &Profile,
        dir: &Path,
        folder: &Path,
        destination: Destination,
    ) -> Result<()> {
        if let Some(old) = &self.retiring {
            ensure!(
                !old.filename.eq_ignore_ascii_case(&self.filename),
                "快捷取消记录和当前入口重叠"
            );
            old.remove_owned(&old.target(folder, destination, &p.id)?)?;
            self.retiring = None;
            write_atomic(&destination.receipt(dir), &serde_json::to_vec(self)?)?;
        }
        Ok(())
    }
}

fn short_id(id: &str) -> Result<String> {
    Ok(uuid::Uuid::parse_str(id)?.simple().to_string()[..8].to_owned())
}

fn file_title(p: &Profile) -> String {
    let mut title: String = p
        .name
        .chars()
        .take(40)
        .map(|c| {
            if c.is_control() || "<>:\"/\\|?*".contains(c) {
                '_'
            } else {
                c
            }
        })
        .collect();
    // Windows also treats names such as CON.txt as devices.
    let stem = title
        .split('.')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_uppercase();
    if matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL")
        || ((stem.starts_with("COM") || stem.starts_with("LPT")) && stem.chars().count() == 4)
    {
        title.insert(0, '_');
    }
    let trimmed = title.trim_matches([' ', '.']);
    if trimmed.is_empty() {
        "应用".into()
    } else {
        trimmed.into()
    }
}

pub(super) fn create(
    p: &Profile,
    dir: &Path,
    folder: &Path,
    destination: Destination,
    exe: &Path,
    explicit: bool,
) -> Result<()> {
    let mut previous = Receipt::load(dir, destination)?;
    if previous.is_none() && !explicit {
        return Ok(());
    }
    if !destination.usable(folder, explicit)? {
        return Ok(());
    }
    if let Some(old) = &mut previous {
        old.finish_retirement(p, dir, folder, destination)?;
    }
    let title = file_title(p);
    if let Some(old) = &previous {
        let old_path = old.target(folder, destination, &p.id)?;
        if let Some(contents) = old.owned_contents(&old_path)? {
            // Receipts predating executable tracking used empty title/executable metadata.
            if old.title == title || old.title.is_empty() {
                if old.executable == exe && old.display_name == p.name && contents == old.bytes {
                    if !old.previous_bytes.is_empty() {
                        let mut finished = previous.unwrap();
                        finished.previous_bytes.clear();
                        write_atomic(&destination.receipt(dir), &serde_json::to_vec(&finished)?)?;
                    }
                    return Ok(());
                }
                let receipt = build_receipt(p, dir, exe, old.filename.clone(), title)?;
                return replace_owned(&old_path, &destination.receipt(dir), receipt, contents);
            }
        } else if !explicit {
            // Only an explicit request can re-add an entry removed or edited by its owner.
            return Ok(());
        }
    }
    fs::create_dir_all(dir)?;
    let short = short_id(&p.id)?;
    let mut available = None;
    for n in 0..100 {
        let tag = match n {
            0 => String::new(),
            1 => format!(" ({short})"),
            _ => format!(" ({short}-{n})"),
        };
        let name = destination.filename(&title, &tag);
        let target = folder.join(&name);
        match fs::symlink_metadata(&target) {
            Ok(_) => continue,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                available = Some((name, target));
                break;
            }
            Err(e) => return Err(e.into()),
        }
    }
    let (name, target) = available.context("没有可用的快捷方式名称")?;
    let mut receipt = build_receipt(p, dir, exe, name, title)?;
    // A deleted old file can free up its own previous name. In that case there is nothing to retire.
    receipt.retiring = previous
        .filter(|old| !old.filename.eq_ignore_ascii_case(&receipt.filename))
        .map(Box::new);
    let mut tmp = NamedTempFile::new_in(folder)?;
    tmp.write_all(&receipt.bytes)?;
    tmp.as_file().sync_all()?;
    tmp.persist_noclobber(&target).context("无法创建快捷方式")?;
    if let Err(err) = write_atomic(&destination.receipt(dir), &serde_json::to_vec(&receipt)?) {
        receipt.remove_owned(&target)?;
        return Err(err);
    }
    notify(&target, SHCNE_CREATE);
    receipt.finish_retirement(p, dir, folder, destination)
}

fn build_receipt(
    p: &Profile,
    dir: &Path,
    exe: &Path,
    filename: String,
    title: String,
) -> Result<Receipt> {
    let stage = Builder::new().prefix("shortcut-").tempdir_in(dir)?;
    let file = stage.path().join("staged.lnk");
    create_link(&file, p, exe, &dir.join("icon.ico"))?;
    Ok(Receipt {
        filename,
        title,
        bytes: read_bounded(&file, 128 * 1024)?,
        executable: exe.into(),
        display_name: p.name.clone(),
        previous_bytes: Vec::new(),
        retiring: None,
    })
}

/// Preserve the shell item's pathname and file identity when the client executable moves.
/// Deny outside writes and renames, then check ownership again using the acquired handle.
fn replace_owned(
    path: &Path,
    receipt_path: &Path,
    mut next: Receipt,
    expected: Vec<u8>,
) -> Result<()> {
    let mut file = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .share_mode(FILE_SHARE_READ)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)?;
    let meta = file.metadata()?;
    ensure!(
        meta.is_file()
            && meta.file_attributes() & 0x400 == 0
            && meta.len() == expected.len() as u64,
        "快捷方式在更新期间已变更，请重试"
    );
    let mut current = Vec::new();
    file.read_to_end(&mut current)?;
    ensure!(current == expected, "快捷方式在更新期间已变更，请重试");
    next.previous_bytes = current;
    write_atomic(receipt_path, &serde_json::to_vec(&next)?)?;
    fn write_contents(file: &mut fs::File, contents: &[u8]) -> std::io::Result<()> {
        file.rewind()?;
        file.write_all(contents)?;
        file.set_len(contents.len() as u64)?;
        file.sync_all()
    }
    if let Err(error) = write_contents(&mut file, &next.bytes) {
        write_contents(&mut file, &next.previous_bytes).context("还原快捷方式失败")?;
        return Err(error.into());
    }
    next.previous_bytes.clear();
    write_atomic(receipt_path, &serde_json::to_vec(&next)?)?;
    drop(file);
    notify(path, SHCNE_UPDATEITEM);
    Ok(())
}

fn notify(path: &Path, event: SHCNE_ID) {
    let wide = HSTRING::from(path.as_os_str());
    unsafe {
        SHChangeNotify(event, SHCNF_PATHW, Some(wide.as_ptr().cast()), None);
    }
}

pub(super) fn refresh(dir: &Path) {
    // The link references a stable .ico pathname. Notify Explorer after replacing the file.
    notify(&dir.join("icon.ico"), SHCNE_UPDATEITEM);
    let Some(id) = dir.file_name().and_then(|s| s.to_str()) else {
        return;
    };
    for destination in Destination::ALL {
        let Ok(Some(receipt)) = Receipt::load(dir, destination) else {
            continue;
        };
        let Ok(folder) = destination.directory() else {
            continue;
        };
        if let Ok(path) = receipt.target(&folder, destination, id) {
            notify(&path, SHCNE_UPDATEITEM);
        }
    }
}

pub(super) fn forget(
    p: &Profile,
    dir: &Path,
    folder: &Path,
    destination: Destination,
) -> Result<()> {
    if let Some(mut receipt) = Receipt::load(dir, destination)? {
        let target = receipt.target(folder, destination, &p.id)?;
        if destination.usable(folder, false)? {
            receipt.finish_retirement(p, dir, folder, destination)?;
            receipt.remove_owned(&target)?;
        }
        fs::remove_file(destination.receipt(dir))?;
    }
    Ok(())
}
