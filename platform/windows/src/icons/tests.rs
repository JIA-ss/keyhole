use super::*;
use image::Rgba;
use tempfile::TempDir;

fn profile() -> Profile {
    serde_json::from_value(serde_json::json!({
        "id":Uuid::new_v4().to_string(), "name":"测试 / 主机", "url":"https://unit.example/",
        "remember_login":false, "remember_password":false, "browser_id":Uuid::new_v4().to_string()
    }))
    .unwrap()
}

#[test]
fn remote_input_has_both_byte_and_dimension_limits() -> Result<()> {
    let bytes = encoded_png(&RgbaImage::new(129, 1))?;
    assert!(remote_image(&bytes).is_err());
    let mut invalid_header = encoded_png(&RgbaImage::new(1, 1))?;
    invalid_header[16..20].copy_from_slice(&u32::MAX.to_be_bytes());
    assert!(remote_image(&invalid_header).is_err());
    assert!(remote_image(&vec![0; REMOTE_BYTES + 1]).is_err());
    assert!(remote_image(BUILTIN).is_err());
    Ok(())
}

#[test]
fn cache_deduplicates_and_follows_source() -> Result<()> {
    let root = TempDir::new()?;
    let mut p = profile();
    let bytes = encoded_png(&RgbaImage::from_pixel(64, 48, Rgba([30, 80, 123, 255])))?;
    assert!(store_at(&p, root.path(), &bytes)?);
    assert!(!store_at(&p, root.path(), &bytes)?);
    let image = profile_image(&p, root.path()).unwrap();
    assert_eq!(image.dimensions(), (64, 64));
    assert_eq!(image.get_pixel(5, 0).0[3], 0);
    let ico = ico::IconDir::read(fs::File::open(root.path().join("icon.ico"))?)?;
    assert_eq!(ico.entries().len(), 5);
    p.url = "https://other.example/".into();
    assert!(profile_image(&p, root.path()).is_none());
    assert!(fallback(None)?.width() > 0);
    Ok(())
}

#[test]
fn shortcut_targets_profile_and_preserves_hand_edited_files() -> Result<()> {
    let root = TempDir::new()?;
    let cache = root.path().join("cache");
    let desktop = root.path().join("desktop");
    fs::create_dir(&desktop)?;
    let p = profile();
    let exe = env::current_exe()?;
    write_atomic(&cache.join("icon.ico"), BUILTIN)?;
    links::create(
        &p,
        &cache,
        &desktop,
        links::Destination::Desktop,
        &exe,
        true,
    )?;
    links::create(
        &p,
        &cache,
        &desktop,
        links::Destination::Desktop,
        &exe,
        true,
    )?;
    let path = desktop.read_dir()?.next().unwrap()?.path();
    assert_eq!(
        path.file_name().unwrap().to_str(),
        Some("测试 _ 主机 - Keyhole.lnk")
    );
    assert_eq!(desktop.read_dir()?.count(), 1);
    check_link(&path, &p, &exe, &cache.join("icon.ico"))?;
    links::forget(&p, &cache, &desktop, links::Destination::Desktop)?;
    assert!(!path.exists());
    fs::write(&path, b"user-created")?;
    links::create(
        &p,
        &cache,
        &desktop,
        links::Destination::Desktop,
        &exe,
        true,
    )?;
    assert_eq!(desktop.read_dir()?.count(), 2);
    links::forget(&p, &cache, &desktop, links::Destination::Desktop)?;
    assert_eq!(desktop.read_dir()?.count(), 1);
    assert_eq!(fs::read(&path)?, b"user-created");
    fs::remove_file(&path)?;
    links::create(
        &p,
        &cache,
        &desktop,
        links::Destination::Desktop,
        &exe,
        true,
    )?;
    fs::write(&path, b"manual edit")?;
    links::forget(&p, &cache, &desktop, links::Destination::Desktop)?;
    assert_eq!(fs::read(path)?, b"manual edit");
    Ok(())
}

#[test]
fn windows_receive_profile_specific_identity_and_relaunch_arguments() -> Result<()> {
    use windows::{
        core::{w, BSTR},
        Win32::{
            Storage::EnhancedStorage::{PKEY_AppUserModel_ID, PKEY_AppUserModel_RelaunchCommand},
            UI::{
                Shell::PropertiesSystem::{IPropertyStore, SHGetPropertyStoreForWindow},
                WindowsAndMessaging::{
                    CreateWindowExW, DestroyWindow, WINDOW_EX_STYLE, WS_OVERLAPPED,
                },
            },
        },
    };
    let p = profile();
    let other = profile();
    let root = TempDir::new()?;
    let exe = env::current_exe()?;
    let icon = root.path().join("test.ico");
    fs::write(&icon, BUILTIN)?;
    unsafe {
        use windows::Win32::System::Com::{
            CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED,
        };
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let window = CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            w!("STATIC"),
            w!(""),
            WS_OVERLAPPED,
            0,
            0,
            1,
            1,
            None,
            None,
            None,
            None,
        )?;
        let test = (|| -> Result<()> {
            let store: IPropertyStore = SHGetPropertyStoreForWindow(window)?;
            for p in [&p, &other] {
                links::identify(window.0 as isize, p, &exe, &icon)?;
                assert_eq!(
                    BSTR::try_from(&store.GetValue(&PKEY_AppUserModel_ID)?)?.to_string(),
                    links::app_id(p)?
                );
                let cmd = BSTR::try_from(&store.GetValue(&PKEY_AppUserModel_RelaunchCommand)?)?
                    .to_string();
                assert_eq!(cmd, format!("\"{}\" --profile {}", exe.display(), p.id));
            }
            Ok(())
        })();
        links::release(window.0 as isize);
        DestroyWindow(window)?;
        CoUninitialize();
        test?;
    }
    Ok(())
}

fn check_link(path: &Path, p: &Profile, exe: &Path, icon: &Path) -> Result<()> {
    use windows::{
        core::{Interface, BSTR, HSTRING},
        Win32::{
            Storage::EnhancedStorage::PKEY_AppUserModel_ID,
            System::Com::{
                CoCreateInstance, CoInitializeEx, CoUninitialize, IPersistFile,
                CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, STGM_READ,
            },
            UI::Shell::{IShellLinkW, PropertiesSystem::IPropertyStore, ShellLink},
        },
    };
    fn text(buffer: &[u16]) -> String {
        String::from_utf16_lossy(
            &buffer[..buffer.iter().position(|&v| v == 0).unwrap_or(buffer.len())],
        )
    }
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let result = (|| -> Result<()> {
            let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
            let file: IPersistFile = link.cast()?;
            file.Load(&HSTRING::from(path.as_os_str()), STGM_READ)?;
            let mut buffer = [0; 2048];
            link.GetPath(&mut buffer, std::ptr::null_mut(), 0)?;
            assert_eq!(fs::canonicalize(text(&buffer))?, fs::canonicalize(exe)?);
            link.GetArguments(&mut buffer)?;
            assert_eq!(text(&buffer), format!("--profile {}", p.id));
            let mut index = 0;
            link.GetIconLocation(&mut buffer, &mut index)?;
            assert_eq!(PathBuf::from(text(&buffer)), icon);
            let properties: IPropertyStore = link.cast()?;
            let id = BSTR::try_from(&properties.GetValue(&PKEY_AppUserModel_ID)?)?;
            assert_eq!(id.to_string(), links::app_id(p)?);
            Ok(())
        })();
        CoUninitialize();
        result
    }
}

#[test]
fn start_menu_and_desktop_keep_independent_receipts_and_user_edits() -> Result<()> {
    use links::Destination::{Desktop, StartMenu};
    let root = TempDir::new()?;
    let cache = root.path().join("Icons");
    let desktop = root.path().join("Desktop");
    let programs = root.path().join("Programs").join("Keyhole");
    let mut p = profile();
    p.name = "微信".into();
    let exe = env::current_exe()?;
    let icon = cache.join("icon.ico");
    write_atomic(&icon, BUILTIN)?;
    fs::create_dir_all(&desktop)?;

    links::create(&p, &cache, &programs, StartMenu, &exe, false)?;
    assert!(!programs.exists());
    links::create(&p, &cache, &desktop, Desktop, &exe, true)?;
    links::create(&p, &cache, &programs, StartMenu, &exe, true)?;
    let first = programs.join("微信.lnk");
    let bytes = fs::read(&first)?;
    links::create(&p, &cache, &programs, StartMenu, &exe, true)?;
    assert_eq!(bytes, fs::read(&first)?);
    check_link(&first, &p, &exe, &icon)?;
    check_link(&desktop.join("微信 - Keyhole.lnk"), &p, &exe, &icon)?;
    assert_eq!(programs.read_dir()?.count(), 1);

    // Two profiles may use the same display name.
    let mut other = profile();
    other.name = p.name.clone();
    let other_cache = root.path().join("Other");
    write_atomic(&other_cache.join("icon.ico"), BUILTIN)?;
    links::create(&other, &other_cache, &programs, StartMenu, &exe, true)?;
    assert_eq!(programs.read_dir()?.count(), 2);
    assert_eq!(bytes, fs::read(&first)?);
    links::forget(&other, &other_cache, &programs, StartMenu)?;
    assert_eq!(programs.read_dir()?.count(), 1);

    let moved = root.path().join("MovedClient.exe");
    fs::copy(&exe, &moved)?;
    links::create(&p, &cache, &programs, StartMenu, &moved, false)?;
    check_link(&first, &p, &moved, &icon)?;
    assert_eq!(programs.read_dir()?.count(), 1);
    p.name = "工作微信".into();
    links::create(&p, &cache, &programs, StartMenu, &moved, false)?;
    assert!(!first.exists());
    let renamed = programs.join("工作微信.lnk");
    check_link(&renamed, &p, &moved, &icon)?;

    // Background repair neither restores user deletions nor overwrites manual edits.
    fs::remove_file(&renamed)?;
    links::create(&p, &cache, &programs, StartMenu, &exe, false)?;
    assert_eq!(programs.read_dir()?.count(), 0);
    fs::write(&renamed, b"owned by the user")?;
    links::create(&p, &cache, &programs, StartMenu, &exe, false)?;
    assert_eq!(programs.read_dir()?.count(), 1);
    links::create(&p, &cache, &programs, StartMenu, &exe, true)?;
    assert_eq!(programs.read_dir()?.count(), 2);
    links::forget(&p, &cache, &programs, StartMenu)?;
    assert_eq!(fs::read(&renamed)?, b"owned by the user");
    assert_eq!(programs.read_dir()?.count(), 1);
    assert!(desktop.join("微信 - Keyhole.lnk").exists());
    links::forget(&p, &cache, &desktop, Desktop)?;
    assert_eq!(desktop.read_dir()?.count(), 0);
    Ok(())
}

#[test]
fn legacy_desktop_entry_retargets_in_place_after_a_write_lock_is_released() -> Result<()> {
    use links::Destination::Desktop;
    use std::os::windows::fs::OpenOptionsExt;
    use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ;
    let root = TempDir::new()?;
    let p = profile();
    let exe = env::current_exe()?;
    let moved = root.path().join("MovedClient.exe");
    fs::copy(&exe, &moved)?;
    let cache = root.path().join("cache");
    let icon = cache.join("icon.ico");
    write_atomic(&icon, BUILTIN)?;
    let desktop = root.path().join("desktop");
    fs::create_dir(&desktop)?;
    links::create(&p, &cache, &desktop, Desktop, &exe, true)?;
    let link = desktop.read_dir()?.next().unwrap()?.path();
    let bytes = fs::read(&link)?;
    let record = Desktop.receipt(&cache);
    let mut legacy: serde_json::Value = serde_json::from_slice(&fs::read(&record)?)?;
    for key in ["title", "executable", "display_name"] {
        legacy.as_object_mut().unwrap().remove(key);
    }
    let legacy = serde_json::to_vec(&legacy)?;
    write_atomic(&record, &legacy)?;
    let lock = fs::OpenOptions::new()
        .read(true)
        .share_mode(FILE_SHARE_READ)
        .open(&link)?;
    assert!(links::create(&p, &cache, &desktop, Desktop, &moved, false).is_err());
    assert_eq!(fs::read(&link)?, bytes);
    assert_eq!(fs::read(&record)?, legacy);
    drop(lock);
    links::create(&p, &cache, &desktop, Desktop, &moved, false)?;
    check_link(&link, &p, &moved, &icon)?;
    assert_eq!(desktop.read_dir()?.count(), 1);
    Ok(())
}

#[test]
fn interrupted_retarget_recovers_a_new_prefix_with_old_tail_and_preserves_an_unrelated_edit(
) -> Result<()> {
    use links::Destination::StartMenu;
    let root = TempDir::new()?;
    let mut p = profile();
    p.name = "Claude".into();
    let long = root
        .path()
        .join(format!("{}.exe", "long-original-name".repeat(9)));
    let short = root.path().join("x.exe");
    let exe = env::current_exe()?;
    fs::copy(&exe, &long)?;
    fs::copy(&exe, &short)?;
    let cache = root.path().join("cache");
    let icon = cache.join("icon.ico");
    write_atomic(&icon, BUILTIN)?;
    let folder = root.path().join("Programs").join("Keyhole");
    let path = folder.join("Claude.lnk");
    links::create(&p, &cache, &folder, StartMenu, &long, true)?;
    let old = fs::read(&path)?;
    links::create(&p, &cache, &folder, StartMenu, &short, false)?;
    let new = fs::read(&path)?;
    assert!(new.len() < old.len());
    let receipt = StartMenu.receipt(&cache);
    let mut journal: serde_json::Value = serde_json::from_slice(&fs::read(&receipt)?)?;
    journal["previous_bytes"] = serde_json::json!(&old);
    let journal = serde_json::to_vec(&journal)?;
    // Model termination immediately before set_len and partway through write_all.
    for prefix in [new.len(), new.len() / 2] {
        let mut partial = old.clone();
        partial[..prefix].copy_from_slice(&new[..prefix]);
        fs::write(&path, &partial)?;
        write_atomic(&receipt, &journal)?;
        links::create(&p, &cache, &folder, StartMenu, &short, false)?;
        check_link(&path, &p, &short, &icon)?;
        assert_eq!(folder.read_dir()?.count(), 1);
        assert!(
            serde_json::from_slice::<serde_json::Value>(&fs::read(&receipt)?)?
                .get("previous_bytes")
                .is_none()
        );
    }
    let mut manual = old;
    manual[0] ^= 0xff;
    fs::write(&path, &manual)?;
    write_atomic(&receipt, &journal)?;
    links::create(&p, &cache, &folder, StartMenu, &short, false)?;
    links::forget(&p, &cache, &folder, StartMenu)?;
    assert_eq!(fs::read(&path)?, manual);
    Ok(())
}

#[test]
fn rename_retries_old_link_cleanup_and_forget_preserves_manual_replacements() -> Result<()> {
    use links::Destination::StartMenu;
    use std::os::windows::fs::OpenOptionsExt;
    use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ;
    for edit_before_forget in [false, true] {
        let root = TempDir::new()?;
        let cache = root.path().join("cache");
        let menu = root.path().join("Programs").join("Keyhole");
        let mut p = profile();
        p.name = "Old".into();
        let exe = env::current_exe()?;
        write_atomic(&cache.join("icon.ico"), BUILTIN)?;
        links::create(&p, &cache, &menu, StartMenu, &exe, true)?;
        let old = menu.join("Old.lnk");
        let lock = fs::OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ)
            .open(&old)?;
        p.name = "Renamed".into();
        assert!(links::create(&p, &cache, &menu, StartMenu, &exe, false).is_err());
        assert!(links::create(&p, &cache, &menu, StartMenu, &exe, true).is_err());
        assert_eq!(menu.read_dir()?.count(), 2);
        let renamed = menu.join("Renamed.lnk");
        check_link(&renamed, &p, &exe, &cache.join("icon.ico"))?;
        drop(lock);
        if edit_before_forget {
            fs::write(&old, b"user replacement")?;
            links::forget(&p, &cache, &menu, StartMenu)?;
            assert_eq!(fs::read(&old)?, b"user replacement");
            assert!(!renamed.exists());
        } else {
            links::create(&p, &cache, &menu, StartMenu, &exe, false)?;
            assert!(!old.exists());
            assert_eq!(menu.read_dir()?.count(), 1);
            links::forget(&p, &cache, &menu, StartMenu)?;
            assert!(!renamed.exists());
        }
    }
    Ok(())
}

/// Supplies a real ShellLink to the standalone Windows launch smoke test.
#[test]
#[ignore = "Requires an explicitly supplied temporary fixture directory"]
fn write_start_menu_launch_fixture() -> Result<()> {
    let root =
        PathBuf::from(env::var_os("KEYHOLE_LNK_FIXTURE_ROOT").context("Missing test fixture")?);
    let location = fs::canonicalize(&root)?;
    let temp = fs::canonicalize(env::temp_dir())?;
    ensure!(
        root.is_absolute() && location.starts_with(&temp) && location != temp,
        "Fixture must be inside TEMP"
    );
    let profile: Profile =
        serde_json::from_slice(&read_bounded(&root.join("profile.json"), 64 * 1024)?)?;
    let id = Uuid::parse_str(&profile.id)?;
    let cache = root.join("Icons").join(id.to_string());
    let menu = root.join("Programs").join("Keyhole");
    let exe = root.join("KeyholeClient.exe");
    ensure!(exe.is_file(), "Missing test executable");
    write_atomic(&cache.join("icon.ico"), BUILTIN)?;
    links::create(
        &profile,
        &cache,
        &menu,
        links::Destination::StartMenu,
        &exe,
        true,
    )
}
