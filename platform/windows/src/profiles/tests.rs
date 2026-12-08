use super::*;
use tempfile::TempDir;

fn load(root: &Path) -> Result<Store> {
    Store::load_from(root.join("roaming"), root.join("local"))
}

fn browser_marker(store: &Store, p: &Profile) -> PathBuf {
    let path = browser_path(&store.local_dir, p).unwrap();
    fs::create_dir_all(&path).unwrap();
    let marker = path.join("fixture");
    fs::write(&marker, []).unwrap();
    marker
}

#[test]
fn address_normalization_preserves_origin_boundary() {
    assert_eq!(
        normalized_url(" TEST.Example:443/path?q=private#private ")
            .unwrap()
            .as_str(),
        "https://test.example/path"
    );
    assert!(same_origin("TEST.example", "https://test.example:443/a"));
    assert!(!same_origin("http://test.example", "https://test.example"));
    assert!(!same_origin(
        "https://test.example:444",
        "https://test.example"
    ));
    assert!(!same_origin(
        "https://test.example.invalid",
        "https://test.example"
    ));
    assert!(!same_origin("data:text/plain,foo", "https://test.example"));
    assert!(normalized_url("https://user@host.example").is_err());
    assert!(normalized_url("ftp://host.example").is_err());
    assert!(normalized_url("https://ignored.example\\@other.example").is_err());
}

#[test]
fn migrates_old_settings_once_and_preserves_original() -> Result<()> {
    let root = TempDir::new()?;
    let old = root.path().join("roaming/settings.json");
    let original = br#"{"serverUrl":"old.example","windowTitle":"My Mac","clearOnExit":false,"fitWindowToPicture":false,"closeToTray":true,"iconPath":"old.ico","window":{"x":-20,"y":1,"width":500,"height":600,"maximized":true}}"#;
    write_atomic(&old, original)?;
    let mut store = load(root.path())?;
    let p = &store.profiles[0];
    assert_eq!(p.name, "My Mac");
    assert_eq!(p.url, "https://old.example/");
    assert!(p.remember_login && !p.remember_password && p.close_to_tray && !p.fit_window);
    assert_eq!(p.icon_path, "old.ico");
    assert_eq!(p.window.as_ref().unwrap().x, -20);
    let id = p.id.clone();
    assert_eq!(load(root.path())?.profiles[0].id, id);
    store.remove(&id)?;
    assert!(load(root.path())?.profiles.is_empty());
    assert_eq!(fs::read(old)?, original);
    Ok(())
}

#[test]
fn profiles_own_data_and_cold_start_cleans_only_ephemeral_or_dangling_data() -> Result<()> {
    let root = TempDir::new()?;
    let mut store = load(root.path())?;
    let first = store.upsert(None, "A", "site.example", true, None, false)?;
    let second = store.upsert(None, "B", "site.example", false, None, false)?;
    let first_marker = browser_marker(&store, &store.profiles[0]);
    let second_marker = browser_marker(&store, &store.profiles[1]);
    let orphan = browser_marker(
        &store,
        &Profile::new("orphan".into(), "https://old.example/".into()),
    );
    assert_ne!(first_marker.parent(), second_marker.parent());
    let mut store = load(root.path())?;
    assert!(first_marker.exists() && !second_marker.exists() && !orphan.exists());
    store.upsert(
        Some(&first),
        "renamed",
        "https://site.example:443/sub",
        true,
        None,
        false,
    )?;
    assert!(first_marker.exists());
    store.upsert(Some(&first), "moved", "site.example:444", true, None, false)?;
    assert!(!first_marker.exists());
    store.remove(&second)?;
    assert_eq!(store.profiles.len(), 1);
    Ok(())
}

#[test]
fn snooze_is_durable_per_profile_and_failed_resume_keeps_its_deadline() -> Result<()> {
    let root = TempDir::new()?;
    let mut store = load(root.path())?;
    let a = store.upsert(None, "WeChat", "one.example", false, None, false)?;
    store.upsert(None, "Claude", "two.example", false, None, false)?;
    let deadline = unix_seconds() + 3600;
    store.set_snoozed_until(&a, Some(deadline))?;
    let mut store = load(root.path())?;
    assert_eq!(store.profiles[0].snoozed_until, Some(deadline));
    assert_eq!(store.profiles[1].snoozed_until, None);
    let old = store.config_dir.clone();
    store.config_dir = old.join("profiles.json"); // A file cannot host a child config file.
    assert!(store.set_snoozed_until(&a, None).is_err());
    assert_eq!(store.profiles[0].snoozed_until, Some(deadline));
    store.config_dir = old;
    store.upsert(Some(&a), "Renamed", "one.example", true, None, false)?;
    assert_eq!(load(root.path())?.profiles[0].snoozed_until, Some(deadline));
    store.set_snoozed_until(&a, None)?;
    assert!(load(root.path())?
        .profiles
        .iter()
        .all(|p| p.snoozed_until.is_none()));
    Ok(())
}

#[test]
fn refuses_unsafe_generation_ids_without_deleting_any_data() -> Result<()> {
    let root = TempDir::new()?;
    let mut store = load(root.path())?;
    store.upsert(None, "A", "site.example", true, None, false)?;
    let marker = browser_marker(&store, &store.profiles[0]);
    let mut config: serde_json::Value =
        serde_json::from_slice(&fs::read(store.config_dir.join("profiles.json"))?)?;
    config["profiles"][0]["browser_id"] = "../outside".into();
    write_atomic(
        &store.config_dir.join("profiles.json"),
        &serde_json::to_vec(&config)?,
    )?;
    assert!(load(root.path()).is_err());
    assert!(marker.exists());
    Ok(())
}

#[cfg(windows)]
#[test]
fn password_is_encrypted_at_rest_and_bound_to_profile_and_origin() -> Result<()> {
    let root = TempDir::new()?;
    let mut store = load(root.path())?;
    let value: String = new_id();
    let first = store.upsert(None, "A", "site.example", true, Some(&value), true)?;
    store.upsert(None, "B", "site.example", true, None, false)?;
    let p = store.profiles[0].clone();
    let encrypted = fs::read(secret_path(
        &store.local_dir,
        p.secret_id.as_deref().unwrap(),
    )?)?;
    assert!(!encrypted
        .windows(value.len())
        .any(|data| data == value.as_bytes()));
    let config = fs::read_to_string(store.config_dir.join("profiles.json"))?;
    assert!(!config.contains(&value));
    assert_eq!(
        load_password(&store.local_dir, &p)?.as_deref(),
        Some(value.as_str())
    );
    let mut moved = p.clone();
    moved.url = "https://site.example:444/".into();
    assert!(load_password(&store.local_dir, &moved).is_err());
    moved.url = p.url.clone();
    moved.id = store.profiles[1].id.clone();
    assert!(load_password(&store.local_dir, &moved).is_err());
    assert!(store
        .upsert(Some(&first), "A", "other.example", true, None, true)
        .is_err());
    assert!(store
        .upsert(
            Some(&first),
            "A",
            "http://site.example",
            true,
            Some(&value),
            true
        )
        .is_err());
    store.upsert(Some(&first), "A", "site.example:443/path", true, None, true)?;
    assert_eq!(
        load_password(&store.local_dir, &store.profiles[0])?.as_deref(),
        Some(value.as_str())
    );
    store.upsert(Some(&first), "A", "other.example", true, None, false)?;
    assert!(load_password(&store.local_dir, &store.profiles[0])?.is_none());
    assert!(!secret_path(&store.local_dir, p.secret_id.as_deref().unwrap())?.exists());
    Ok(())
}

#[cfg(windows)]
#[test]
fn failed_commit_rolls_back_secret_replacement() -> Result<()> {
    let root = TempDir::new()?;
    let mut store = load(root.path())?;
    let first_secret = new_id();
    let id = store.upsert(None, "A", "site.example", true, Some(&first_secret), true)?;
    let blocked_path = root.path().join("blocked");
    fs::write(&blocked_path, [])?;
    store.config_dir = blocked_path;
    assert!(store
        .upsert(
            Some(&id),
            "changed",
            "site.example",
            true,
            Some(&new_id()),
            true
        )
        .is_err());
    assert_eq!(store.profiles[0].name, "A");
    assert_eq!(fs::read_dir(store.local_dir.join("vault"))?.count(), 1);
    let original = load(root.path())?;
    assert_eq!(
        load_password(&original.local_dir, &original.profiles[0])?.as_deref(),
        Some(first_secret.as_str())
    );
    Ok(())
}
