use super::{read_bounded, write_atomic};
use crate::profiles::Profile;
use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::Write,
    os::windows::{ffi::OsStringExt, fs::MetadataExt},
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
            FOLDERID_Desktop, IShellLinkW,
            PropertiesSystem::{IPropertyStore, SHGetPropertyStoreForWindow},
            SHChangeNotify, SHGetKnownFolderPath, ShellLink, KF_FLAG_DEFAULT, SHCNE_UPDATEITEM,
            SHCNF_PATHW,
        },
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

pub(super) fn desktop() -> Result<PathBuf> {
    unsafe {
        let raw = SHGetKnownFolderPath(&FOLDERID_Desktop, KF_FLAG_DEFAULT, None)?;
        let path = std::ffi::OsString::from_wide(raw.as_wide());
        CoTaskMemFree(Some(raw.as_ptr().cast()));
        Ok(path.into())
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
}

impl Receipt {
    fn load(dir: &Path) -> Result<Option<Self>> {
        let file = dir.join("shortcut.json");
        if !file.try_exists()? {
            return Ok(None);
        }
        let bytes = read_bounded(&file, 512 * 1024)?;
        Ok(Some(serde_json::from_slice(&bytes)?))
    }

    fn target(&self, desktop: &Path, id: &str) -> Result<PathBuf> {
        ensure!(
            (self.filename.ends_with(" - Keyhole.lnk")
                || (self
                    .filename
                    .contains(&format!(" - Keyhole ({short}", short = short_id(id)?))
                    && self.filename.ends_with(").lnk"))
                || (self.filename.starts_with("Keyhole - ")
                    && self.filename.ends_with(&format!(" [{id}].lnk"))))
                && !self
                    .filename
                    .chars()
                    .any(|c| c.is_control() || "<>:\"/\\|?*".contains(c)),
            "桌面快捷方式文件名无效"
        );
        Ok(desktop.join(&self.filename))
    }

    fn unchanged(&self, path: &Path) -> Result<bool> {
        let meta = match fs::symlink_metadata(path) {
            Ok(meta) => meta,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Err(e) => return Err(e.into()),
        };
        if !meta.is_file()
            || meta.file_attributes() & 0x400 != 0
            || meta.len() != self.bytes.len() as u64
        {
            return Ok(false);
        }
        Ok(read_bounded(path, 128 * 1024)? == self.bytes)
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

pub(super) fn create(p: &Profile, dir: &Path, desktop: &Path, exe: &Path) -> Result<()> {
    fs::create_dir_all(dir)?;
    let previous = Receipt::load(dir)?;
    let title = file_title(p);
    if let Some(old) = &previous {
        let old_path = old.target(desktop, &p.id)?;
        if old.title == title && old.executable == exe && old.unchanged(&old_path)? {
            return Ok(());
        }
    }
    let short = short_id(&p.id)?;
    let mut available = None;
    for n in 0..100 {
        let tag = match n {
            0 => String::new(),
            1 => format!(" ({short})"),
            _ => format!(" ({short}-{n})"),
        };
        let name = format!("{title} - Keyhole{tag}.lnk");
        let target = desktop.join(&name);
        match fs::symlink_metadata(&target) {
            Ok(_) => continue,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                available = Some((name, target));
                break;
            }
            Err(e) => return Err(e.into()),
        }
    }
    let (name, target) = available.context("桌面上没有可用的快捷方式名称")?;
    // IPersistFile writes to a unique private staging directory; publishing to the desktop
    // uses an exclusive create. Even a racing process cannot replace an unrelated link.
    let stage = Builder::new().prefix("shortcut-").tempdir_in(dir)?;
    let file = stage.path().join("staged.lnk");
    create_link(&file, p, exe, &dir.join("icon.ico"))?;
    let bytes = read_bounded(&file, 128 * 1024)?;
    let mut tmp = NamedTempFile::new_in(desktop)?;
    tmp.write_all(&bytes)?;
    tmp.as_file().sync_all()?;
    tmp.persist_noclobber(&target)
        .context("无法创建桌面快捷方式")?;
    let receipt = Receipt {
        filename: name,
        bytes,
        title,
        executable: exe.into(),
    };
    if let Err(err) = write_atomic(&dir.join("shortcut.json"), &serde_json::to_vec(&receipt)?) {
        if receipt.unchanged(&target)? {
            fs::remove_file(&target)?;
        }
        return Err(err);
    }
    if let Some(old) = previous {
        let old_path = old.target(desktop, &p.id)?;
        if old_path != target && old.unchanged(&old_path)? {
            fs::remove_file(old_path)?;
        }
    }
    notify(&target);
    Ok(())
}

fn notify(path: &Path) {
    let wide = HSTRING::from(path.as_os_str());
    unsafe {
        SHChangeNotify(
            SHCNE_UPDATEITEM,
            SHCNF_PATHW,
            Some(wide.as_ptr().cast()),
            None,
        );
    }
}

pub(super) fn refresh(dir: &Path) {
    // The link references a stable .ico pathname. Notify Explorer after replacing the file.
    notify(&dir.join("icon.ico"));
    if let (Ok(Some(receipt)), Ok(desktop), Some(id)) = (
        Receipt::load(dir),
        desktop(),
        dir.file_name().and_then(|s| s.to_str()),
    ) {
        if let Ok(path) = receipt.target(&desktop, id) {
            notify(&path);
        }
    }
}

pub(super) fn forget(p: &Profile, dir: &Path, desktop: &Path) -> Result<()> {
    if let Some(receipt) = Receipt::load(dir)? {
        let target = receipt.target(desktop, &p.id)?;
        if receipt.unchanged(&target)? {
            fs::remove_file(target)?;
        }
        fs::remove_file(dir.join("shortcut.json"))?;
    }
    Ok(())
}
