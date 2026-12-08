use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    env, fs,
    io::{ErrorKind, Write},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};
use tempfile::NamedTempFile;
use url::Url;
use uuid::Uuid;

#[cfg(test)]
mod tests;
mod vault;

fn yes() -> bool {
    true
}
fn new_id() -> String {
    Uuid::new_v4().to_string()
}

pub fn unix_seconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Placement {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub maximized: bool,
    /// New records round-trip the native restore rectangle in workspace coordinates.
    /// Older records use an outer screen origin and a client-area size.
    #[serde(default)]
    pub workspace_bounds: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Profile {
    pub id: String,
    pub name: String,
    pub url: String,
    pub remember_login: bool,
    pub remember_password: bool,
    #[serde(default = "yes")]
    pub fit_window: bool,
    #[serde(default = "yes")]
    pub borderless: bool,
    #[serde(default)]
    pub always_on_top: bool,
    #[serde(default)]
    pub close_to_tray: bool,
    /// Local tray notification preference, in UTC seconds since the Unix epoch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snoozed_until: Option<u64>,
    #[serde(default)]
    pub icon_path: String,
    #[serde(default)]
    pub window: Option<Placement>,
    // Immutable, locally stored generations. An interrupted configuration update cannot
    // replace the browser data or password of the last committed configuration.
    browser_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    secret_id: Option<String>,
}

impl Profile {
    fn new(name: String, url: String) -> Self {
        Self {
            id: new_id(),
            name,
            url,
            remember_login: false,
            remember_password: false,
            fit_window: true,
            borderless: true,
            always_on_top: false,
            close_to_tray: true,
            snoozed_until: None,
            icon_path: String::new(),
            window: None,
            browser_id: new_id(),
            secret_id: None,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LegacySettings {
    #[serde(default)]
    server_url: Option<String>,
    #[serde(default)]
    window_title: Option<String>,
    #[serde(default = "yes")]
    clear_on_exit: bool,
    #[serde(default = "yes")]
    fit_window_to_picture: bool,
    #[serde(default)]
    close_to_tray: bool,
    #[serde(default)]
    icon_path: Option<String>,
    #[serde(default)]
    window: Option<Placement>,
}

#[derive(Deserialize, Serialize)]
struct Config {
    version: u32,
    profiles: Vec<Profile>,
}

pub struct Store {
    pub profiles: Vec<Profile>,
    config_dir: PathBuf,
    local_dir: PathBuf,
}

fn app_dir(variable: &str) -> Result<PathBuf> {
    let value = env::var_os(variable).context(format!("找不到 {variable}"))?;
    let base = PathBuf::from(value);
    ensure!(base.is_absolute(), "{variable} 需要是绝对路径");
    Ok(base.join("KeyholeClient"))
}

fn read_optional(file: &Path) -> Result<Option<Vec<u8>>> {
    match fs::read(file) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e).context("读取客户端配置失败"),
    }
}

pub(crate) fn normalized_url(text: &str) -> Result<Url> {
    let text = text.trim();
    ensure!(!text.is_empty(), "请填写服务地址");
    ensure!(
        !text.contains('\\') && !text.chars().any(char::is_control),
        "地址含有无效字符"
    );
    let address = if text.contains("://") {
        text.to_owned()
    } else {
        format!("https://{text}")
    };
    let mut url = Url::parse(&address).context("地址格式无效")?;
    ensure!(
        matches!(url.scheme(), "http" | "https") && url.has_host(),
        "地址需使用 HTTP 或 HTTPS"
    );
    ensure!(
        url.username().is_empty() && url.password().is_none(),
        "地址里不能包含用户名或密码"
    );
    url.set_query(None);
    url.set_fragment(None);
    Ok(url)
}

pub fn same_origin(a: &str, b: &str) -> bool {
    match (normalized_url(a), normalized_url(b)) {
        (Ok(a), Ok(b)) => a.origin() == b.origin(),
        _ => false,
    }
}

fn valid_id(id: &str) -> bool {
    Uuid::try_parse(id).is_ok_and(|value| value.hyphenated().to_string() == id)
}

fn validate(profiles: &[Profile]) -> Result<()> {
    let mut ids = HashSet::new();
    let mut browsers = HashSet::new();
    let mut secrets = HashSet::new();
    for p in profiles {
        ensure!(valid_id(&p.id) && ids.insert(&p.id), "连接标识重复或无效");
        ensure!(
            valid_id(&p.browser_id) && browsers.insert(&p.browser_id),
            "浏览器目录标识重复或无效"
        );
        let url = normalized_url(&p.url)?;
        ensure!(p.url == url.as_str(), "保存的服务地址格式无效");
        ensure!(
            p.remember_password == p.secret_id.is_some(),
            "连接密码配置不完整"
        );
        if let Some(id) = &p.secret_id {
            ensure!(
                url.scheme() == "https" && valid_id(id) && secrets.insert(id),
                "凭据来源或标识无效"
            );
        }
    }
    Ok(())
}

fn write_atomic(file: &Path, bytes: &[u8]) -> Result<()> {
    let parent = file.parent().context("无效的客户端配置路径")?;
    fs::create_dir_all(parent)?;
    let mut tmp = NamedTempFile::new_in(parent)?;
    tmp.write_all(bytes)?;
    tmp.as_file().sync_all()?;
    tmp.persist(file).context("保存客户端数据失败")?;
    Ok(())
}

fn browser_path(local: &Path, profile: &Profile) -> Result<PathBuf> {
    ensure!(valid_id(&profile.browser_id), "浏览器目录标识无效");
    Ok(local.join("Profiles").join(&profile.browser_id))
}

pub fn data_dir(profile: &Profile) -> Result<PathBuf> {
    browser_path(&app_dir("LOCALAPPDATA")?, profile)
}

fn clear_browser(local: &Path, profile: &Profile) -> Result<()> {
    let path = browser_path(local, profile)?;
    remove_browser_dir(local, &path)
}

fn remove_browser_dir(local: &Path, path: &Path) -> Result<()> {
    let root = local.join("Profiles");
    ensure!(
        path.parent() == Some(root.as_path())
            && path
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(valid_id),
        "浏览器清理路径无效"
    );
    // A user-created junction anywhere below the application directory must not redirect
    // an operation targeting this application's private browser data.
    for parent in [local, root.as_path(), path] {
        let metadata = match fs::symlink_metadata(parent) {
            Ok(m) => m,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
        };
        ensure!(
            metadata.is_dir() && !is_link(&metadata),
            "浏览器数据路径应为本地目录"
        );
    }
    fs::remove_dir_all(path).context("浏览器数据目录仍在使用或无法清除")
}

#[cfg(windows)]
fn is_link(m: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    m.file_attributes() & 0x400 != 0 // FILE_ATTRIBUTE_REPARSE_POINT (includes junctions)
}

#[cfg(not(windows))]
fn is_link(m: &fs::Metadata) -> bool {
    m.is_symlink()
}

pub fn clear_data(profile: &Profile) -> Result<()> {
    clear_browser(&app_dir("LOCALAPPDATA")?, profile)
}

fn secret_path(local: &Path, id: &str) -> Result<PathBuf> {
    ensure!(valid_id(id), "凭据标识无效");
    Ok(local.join("vault").join(id))
}

fn secret_entropy(profile: &Profile) -> Result<String> {
    let url = normalized_url(&profile.url)?;
    ensure!(url.scheme() == "https", "只可为 HTTPS 服务保存密码");
    Ok(format!(
        "KeyholeClient/v1/{}/{}",
        profile.id,
        url.origin().ascii_serialization()
    ))
}

fn load_password(local: &Path, profile: &Profile) -> Result<Option<String>> {
    let Some(id) = &profile.secret_id else {
        return Ok(None);
    };
    if !profile.remember_password {
        return Ok(None);
    }
    let Some(encrypted) = read_optional(&secret_path(local, id)?)? else {
        return Ok(None);
    };
    let plaintext = vault::unprotect(&encrypted, secret_entropy(profile)?.as_bytes())?;
    Ok(Some(
        String::from_utf8(plaintext).context("无法读取已保存的密码")?,
    ))
}

pub fn password(profile: &Profile) -> Result<Option<String>> {
    load_password(&app_dir("LOCALAPPDATA")?, profile)
}

impl Store {
    /// Load after single-instance admission and before creating any WebView.
    pub fn load() -> Result<Self> {
        Self::load_from(app_dir("APPDATA")?, app_dir("LOCALAPPDATA")?)
    }

    fn load_from(config_dir: PathBuf, local_dir: PathBuf) -> Result<Self> {
        let mut store = Self {
            profiles: Vec::new(),
            config_dir,
            local_dir,
        };
        let file = store.config_dir.join("profiles.json");
        if let Some(bytes) = read_optional(&file)? {
            let config: Config = serde_json::from_slice(&bytes).context("连接配置损坏")?;
            ensure!(config.version == 1, "不支持的连接配置版本");
            validate(&config.profiles)?;
            store.profiles = config.profiles;
        } else if let Some(bytes) = read_optional(&store.config_dir.join("settings.json"))? {
            // Older .NET writers can prepend the UTF-8 BOM.
            let legacy: LegacySettings =
                serde_json::from_slice(bytes.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(&bytes))
                    .context("旧版客户端设置损坏")?;
            if let Some(address) = legacy.server_url.filter(|s| !s.trim().is_empty()) {
                let url = normalized_url(&address)?;
                let name = legacy
                    .window_title
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| "Keyhole".into());
                let mut p = Profile::new(name.trim().into(), url.into());
                p.remember_login = !legacy.clear_on_exit;
                p.fit_window = legacy.fit_window_to_picture;
                p.close_to_tray = legacy.close_to_tray;
                p.icon_path = legacy.icon_path.unwrap_or_default();
                p.window = legacy.window;
                store.profiles.push(p);
            }
            store.save()?;
        }
        store.cleanup_unused()?;
        for profile in store.profiles.iter().filter(|p| !p.remember_login) {
            clear_browser(&store.local_dir, profile)?;
        }
        Ok(store)
    }

    fn write_profiles(&self, profiles: &[Profile]) -> Result<()> {
        validate(profiles)?;
        let bytes = serde_json::to_vec_pretty(&Config {
            version: 1,
            profiles: profiles.to_vec(),
        })?;
        write_atomic(&self.config_dir.join("profiles.json"), &bytes)
    }

    pub fn save(&self) -> Result<()> {
        self.write_profiles(&self.profiles)
    }

    pub fn set_snoozed_until(&mut self, id: &str, until: Option<u64>) -> Result<()> {
        let mut next = self.profiles.clone();
        let profile = next
            .iter_mut()
            .find(|p| p.id == id)
            .context("找不到这个连接")?;
        profile.snoozed_until = until;
        self.commit(next)
    }

    pub fn set_always_on_top(&mut self, id: &str, pinned: bool) -> Result<()> {
        let mut next = self.profiles.clone();
        let profile = next
            .iter_mut()
            .find(|p| p.id == id)
            .context("找不到这个连接")?;
        profile.always_on_top = pinned;
        self.commit(next)
    }

    #[cfg(test)]
    pub fn upsert(
        &mut self,
        id: Option<&str>,
        name: &str,
        url: &str,
        remember_login: bool,
        new_password: Option<&str>,
        remember_password: bool,
    ) -> Result<String> {
        self.upsert_with_preferences(
            id,
            name,
            url,
            remember_login,
            new_password,
            remember_password,
            None,
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn upsert_with_preferences(
        &mut self,
        id: Option<&str>,
        name: &str,
        url: &str,
        remember_login: bool,
        new_password: Option<&str>,
        remember_password: bool,
        fit_window: Option<bool>,
        close_to_tray: Option<bool>,
    ) -> Result<String> {
        let url = normalized_url(url)?;
        let name = name.trim();
        let name = if name.is_empty() {
            url.host_str().context("请填写连接名称")?
        } else {
            name
        };
        ensure!(
            name.chars().count() <= 128 && !name.chars().any(char::is_control),
            "连接名称无效"
        );
        let index = id
            .map(|key| {
                self.profiles
                    .iter()
                    .position(|p| p.id == key)
                    .context("找不到这个连接")
            })
            .transpose()?;
        let mut profile = index
            .map(|i| self.profiles[i].clone())
            .unwrap_or_else(|| Profile::new(name.into(), url.to_string()));
        let origin_changed = !same_origin(&profile.url, url.as_str());
        if origin_changed || (profile.remember_login && !remember_login) {
            profile.browser_id = new_id();
        }
        if origin_changed || !remember_password {
            profile.secret_id = None;
        }
        profile.name = name.into();
        profile.url = url.to_string();
        profile.remember_login = remember_login;
        profile.remember_password = remember_password;
        if let Some(v) = fit_window {
            profile.fit_window = v;
        }
        if let Some(v) = close_to_tray {
            profile.close_to_tray = v;
        }

        let mut staged = None;
        if remember_password {
            let entropy = secret_entropy(&profile)?;
            if let Some(value) = new_password.filter(|s| !s.is_empty()) {
                ensure!(value.len() <= 1024, "密码过长");
                let bytes = vault::protect(value.as_bytes(), entropy.as_bytes())?;
                let key = new_id();
                let path = secret_path(&self.local_dir, &key)?;
                write_atomic(&path, &bytes)?;
                profile.secret_id = Some(key);
                staged = Some(path);
            } else {
                let existing = profile.secret_id.as_deref().context("请为该服务输入密码")?;
                ensure!(
                    secret_path(&self.local_dir, existing)?.is_file(),
                    "请重新输入该服务的密码"
                );
            }
        }

        let profile_id = profile.id.clone();
        let mut next = self.profiles.clone();
        if let Some(i) = index {
            next[i] = profile;
        } else {
            next.push(profile);
        }
        if let Err(e) = self.commit(next) {
            if let Some(path) = staged {
                let _ = fs::remove_file(path);
            }
            return Err(e);
        }
        Ok(profile_id)
    }

    pub fn remove(&mut self, id: &str) -> Result<()> {
        let index = self
            .profiles
            .iter()
            .position(|p| p.id == id)
            .context("找不到这个连接")?;
        let mut next = self.profiles.clone();
        next.remove(index);
        self.commit(next)
    }

    fn commit(&mut self, next: Vec<Profile>) -> Result<()> {
        self.write_profiles(&next)?;
        self.profiles = next;
        // WebView2 may hold a directory briefly after its last window closes.
        // Detached generations are inaccessible and are retried at the next cold start.
        let _ = self.cleanup_unused();
        Ok(())
    }

    fn cleanup_unused(&self) -> Result<()> {
        for is_browser in [false, true] {
            let root = self
                .local_dir
                .join(if is_browser { "Profiles" } else { "vault" });
            for dir in [&self.local_dir, &root] {
                match fs::symlink_metadata(dir) {
                    Ok(m) => ensure!(m.is_dir() && !is_link(&m), "客户端数据路径应为本地目录"),
                    Err(e) if e.kind() == ErrorKind::NotFound => break,
                    Err(e) => return Err(e.into()),
                }
            }
            let entries = match fs::read_dir(&root) {
                Ok(entries) => entries,
                Err(e) if e.kind() == ErrorKind::NotFound => continue,
                Err(e) => return Err(e.into()),
            };
            for entry in entries {
                let entry = entry?;
                let name = entry.file_name();
                let Some(id) = name.to_str().filter(|s| valid_id(s)) else {
                    continue;
                };
                if is_browser {
                    if !self.profiles.iter().any(|p| p.browser_id == id) {
                        remove_browser_dir(&self.local_dir, &entry.path())?;
                    }
                } else if !self
                    .profiles
                    .iter()
                    .any(|p| p.secret_id.as_deref() == Some(id))
                {
                    fs::remove_file(entry.path())?;
                }
            }
        }
        Ok(())
    }
}
