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
    use windows::{
        core::{Interface, HSTRING},
        Win32::{
            System::Com::{
                CoCreateInstance, CoInitializeEx, CoUninitialize, IPersistFile,
                CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, STGM_READ,
            },
            UI::Shell::{IShellLinkW, ShellLink},
        },
    };
    let root = TempDir::new()?;
    let cache = root.path().join("cache");
    let desktop = root.path().join("desktop");
    fs::create_dir(&desktop)?;
    let p = profile();
    let exe = env::current_exe()?;
    write_atomic(&cache.join("icon.ico"), BUILTIN)?;
    links::create(&p, &cache, &desktop, &exe)?;
    links::create(&p, &cache, &desktop, &exe)?;
    let path = desktop.read_dir()?.next().unwrap()?.path();
    assert_eq!(
        path.file_name().unwrap().to_str(),
        Some("测试 _ 主机 - Keyhole.lnk")
    );
    assert_eq!(desktop.read_dir()?.count(), 1);
    let result: Result<()> = unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let check = (|| -> Result<()> {
            let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
            let persist: IPersistFile = link.cast()?;
            persist.Load(&HSTRING::from(path.as_os_str()), STGM_READ)?;
            let properties: windows::Win32::UI::Shell::PropertiesSystem::IPropertyStore =
                link.cast()?;
            let value = properties
                .GetValue(&windows::Win32::Storage::EnhancedStorage::PKEY_AppUserModel_ID)?;
            assert_eq!(
                windows::core::BSTR::try_from(&value)?.to_string(),
                links::app_id(&p)?
            );
            let mut args = [0; 256];
            link.GetArguments(&mut args)?;
            let len = args.iter().position(|&c| c == 0).unwrap();
            assert_eq!(
                String::from_utf16(&args[..len])?,
                format!("--profile {}", p.id)
            );
            let mut icon = [0; 1024];
            let mut index = 0;
            link.GetIconLocation(&mut icon, &mut index)?;
            let len = icon.iter().position(|&c| c == 0).unwrap();
            assert_eq!(
                PathBuf::from(String::from_utf16(&icon[..len])?),
                cache.join("icon.ico")
            );
            Ok(())
        })();
        CoUninitialize();
        check
    };
    result?;
    links::forget(&p, &cache, &desktop)?;
    assert!(!path.exists());
    fs::write(&path, b"user-created")?;
    links::create(&p, &cache, &desktop, &exe)?;
    assert_eq!(desktop.read_dir()?.count(), 2);
    links::forget(&p, &cache, &desktop)?;
    assert_eq!(desktop.read_dir()?.count(), 1);
    assert_eq!(fs::read(&path)?, b"user-created");
    fs::remove_file(&path)?;
    links::create(&p, &cache, &desktop, &exe)?;
    fs::write(&path, b"manual edit")?;
    links::forget(&p, &cache, &desktop)?;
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
