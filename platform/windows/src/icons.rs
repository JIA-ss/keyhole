use crate::profiles::Profile;
use anyhow::{ensure, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use image::{imageops, ImageFormat, ImageReader, Limits, RgbaImage};
use std::{
    env, fs,
    io::{Cursor, Read, Write},
    path::{Path, PathBuf},
};
use tempfile::NamedTempFile;
use uuid::Uuid;

mod links;
#[cfg(test)]
mod tests;

const BUILTIN: &[u8] = include_bytes!("../assets/keyhole.ico");
const REMOTE_BYTES: usize = 128 * 1024;
const LOCAL_BYTES: usize = 2 * 1024 * 1024;

fn directory(p: &Profile) -> Result<PathBuf> {
    let id = Uuid::parse_str(&p.id)?;
    ensure!(id.to_string() == p.id, "图标配置标识无效");
    let root: PathBuf = env::var_os("LOCALAPPDATA")
        .context("找不到本地应用目录")?
        .into();
    ensure!(root.is_absolute(), "本地应用目录无效");
    Ok(root
        .join("KeyholeClient")
        .join("Icons")
        .join(id.to_string()))
}

fn read_bounded(path: &Path, limit: usize) -> Result<Vec<u8>> {
    let mut data = Vec::new();
    fs::File::open(path)?
        .take(limit as u64 + 1)
        .read_to_end(&mut data)?;
    ensure!(data.len() <= limit, "图标文件过大");
    Ok(data)
}

fn decode(bytes: &[u8], format: ImageFormat, dimension: u32) -> Result<RgbaImage> {
    let mut reader = ImageReader::with_format(Cursor::new(bytes), format);
    let mut limits = Limits::default();
    limits.max_image_width = Some(dimension);
    limits.max_image_height = Some(dimension);
    limits.max_alloc = Some(8 * 1024 * 1024);
    reader.limits(limits);
    Ok(reader.decode()?.into_rgba8())
}

fn remote_image(bytes: &[u8]) -> Result<RgbaImage> {
    ensure!(
        bytes.len() <= REMOTE_BYTES && bytes.len() >= 33,
        "远端图标大小无效"
    );
    ensure!(
        &bytes[..16] == b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR",
        "远端图标必须为 PNG"
    );
    let width = u32::from_be_bytes(bytes[16..20].try_into()?);
    let height = u32::from_be_bytes(bytes[20..24].try_into()?);
    ensure!(
        (1..=128).contains(&width) && (1..=128).contains(&height),
        "远端图标尺寸必须在 128 像素以内"
    );
    let decoded = decode(bytes, ImageFormat::Png, 128)?;
    if width == height {
        return Ok(decoded);
    }
    let size = width.max(height);
    let mut square = RgbaImage::new(size, size);
    imageops::replace(
        &mut square,
        &decoded,
        ((size - width) / 2).into(),
        ((size - height) / 2).into(),
    );
    Ok(square)
}

fn encoded_png(image: &RgbaImage) -> Result<Vec<u8>> {
    let mut output = Cursor::new(Vec::new());
    image.write_to(&mut output, ImageFormat::Png)?;
    Ok(output.into_inner())
}

fn encoded_ico(image: &RgbaImage) -> Result<Vec<u8>> {
    let mut icon = ico::IconDir::new(ico::ResourceType::Icon);
    for size in [16, 32, 48, 64, 128] {
        let rgba = imageops::resize(image, size, size, imageops::FilterType::Lanczos3);
        let pixels = ico::IconImage::from_rgba_data(size, size, rgba.into_raw());
        icon.add_entry(ico::IconDirEntry::encode(&pixels)?);
    }
    let mut bytes = Vec::new();
    icon.write(&mut bytes)?;
    Ok(bytes)
}

fn origin(p: &Profile) -> Result<String> {
    Ok(url::Url::parse(&p.url)?.origin().ascii_serialization())
}

fn profile_image(p: &Profile, dir: &Path) -> Option<RgbaImage> {
    if read_bounded(&dir.join("origin"), 1024).ok()?.as_slice() != origin(p).ok()?.as_bytes() {
        return None;
    }
    remote_image(&read_bounded(&dir.join("icon.png"), REMOTE_BYTES).ok()?).ok()
}

fn fallback(p: Option<&Profile>) -> Result<RgbaImage> {
    if let Some(profile) = p {
        let path = Path::new(&profile.icon_path);
        // A local custom icon from the old settings can still be used before first contact.
        if path.is_file() {
            if let Ok(bytes) = read_bounded(path, LOCAL_BYTES) {
                if let Ok(format @ (ImageFormat::Ico | ImageFormat::Png)) =
                    image::guess_format(&bytes)
                {
                    if let Ok(image) = decode(&bytes, format, 1024) {
                        return Ok(image);
                    }
                }
            }
        }
    }
    decode(BUILTIN, ImageFormat::Ico, 256)
}

fn resolve(p: Option<&Profile>) -> Result<RgbaImage> {
    if let Some(p) = p {
        if let Some(image) = directory(p).ok().and_then(|dir| profile_image(p, &dir)) {
            return Ok(image);
        }
    }
    fallback(p)
}

fn scaled(p: Option<&Profile>, size: u32) -> Result<Vec<u8>> {
    Ok(imageops::resize(&resolve(p)?, size, size, imageops::FilterType::Lanczos3).into_raw())
}

pub fn data_url(p: &Profile) -> Option<String> {
    let pixels = scaled(Some(p), 48).ok()?;
    let png = encoded_png(&RgbaImage::from_raw(48, 48, pixels)?).ok()?;
    Some(format!("data:image/png;base64,{}", STANDARD.encode(png)))
}

pub fn window_icon(p: Option<&Profile>) -> Option<tao::window::Icon> {
    tao::window::Icon::from_rgba(scaled(p, 48).ok()?, 48, 48).ok()
}

// Windows keeps the title-bar icon (ICON_SMALL) and the taskbar/Alt-Tab
// icon (ICON_BIG) separately. Supply both from the same app image.
pub fn taskbar_icon(p: Option<&Profile>) -> Option<tao::window::Icon> {
    tao::window::Icon::from_rgba(scaled(p, 128).ok()?, 128, 128).ok()
}

pub fn tray_icon() -> Result<tray_icon::Icon> {
    Ok(tray_icon::Icon::from_rgba(scaled(None, 32)?, 32, 32)?)
}

/// Keep the application identifiable in both phases of the tray pulse.
pub fn tray_pixels(profile: &Profile, unread: bool) -> Result<Vec<u8>> {
    let mut pixels = scaled(Some(profile), 32)?;
    if unread {
        for y in 0..14_i32 {
            for x in 18..32_i32 {
                let distance = (x - 25).pow(2) + (y - 6).pow(2);
                let color = match distance {
                    0..=23 => [226, 46, 62, 255],
                    24..=36 => [255, 255, 255, 255],
                    _ => continue,
                };
                let offset = (y * 32 + x) as usize * 4;
                pixels[offset..offset + 4].copy_from_slice(&color);
            }
        }
    }
    Ok(pixels)
}

pub fn menu_icon(p: &Profile) -> Option<tray_icon::menu::Icon> {
    tray_icon::menu::Icon::from_rgba(scaled(Some(p), 16).ok()?, 16, 16).ok()
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path.parent().context("图标路径无效")?;
    fs::create_dir_all(parent)?;
    let mut tmp = NamedTempFile::new_in(parent)?;
    tmp.write_all(bytes)?;
    tmp.as_file().sync_all()?;
    tmp.persist(path)?;
    Ok(())
}

fn store_at(p: &Profile, dir: &Path, bytes: &[u8]) -> Result<bool> {
    let image = remote_image(bytes)?;
    let png = encoded_png(&image)?;
    let source = origin(p)?;
    if read_bounded(&dir.join("origin"), 1024).ok().as_deref() == Some(source.as_bytes())
        && read_bounded(&dir.join("icon.png"), REMOTE_BYTES)
            .ok()
            .as_ref()
            == Some(&png)
        && dir.join("icon.ico").is_file()
    {
        return Ok(false);
    }
    let ico = encoded_ico(&image)?;
    write_atomic(&dir.join("icon.ico"), &ico)?;
    write_atomic(&dir.join("icon.png"), &png)?;
    write_atomic(&dir.join("origin"), source.as_bytes())?;
    Ok(true)
}

pub fn store_icon(p: &Profile, bytes: &[u8]) -> Result<bool> {
    let dir = directory(p)?;
    let changed = store_at(p, &dir, bytes)?;
    if changed {
        links::refresh(&dir);
    }
    Ok(changed)
}

fn shell_icon(p: &Profile, dir: &Path) -> Result<PathBuf> {
    let ico = dir.join("icon.ico");
    if !ico.is_file() || profile_image(p, dir).is_none() {
        write_atomic(&ico, &encoded_ico(&fallback(Some(p))?)?)?;
    }
    Ok(ico)
}

pub fn identify_window(p: &Profile, window: &tao::window::Window) -> Result<()> {
    use tao::platform::windows::WindowExtWindows;
    links::identify(
        window.hwnd(),
        p,
        &env::current_exe()?,
        &shell_icon(p, &directory(p)?)?,
    )
}

pub fn release_window(window: &tao::window::Window) {
    use tao::platform::windows::WindowExtWindows;
    links::release(window.hwnd());
}

pub fn shortcut(p: &Profile) -> Result<()> {
    create_shortcut(p, links::Destination::Desktop)
}

pub fn start_menu_shortcut(p: &Profile) -> Result<()> {
    create_shortcut(p, links::Destination::StartMenu)
}

fn create_shortcut(p: &Profile, destination: links::Destination) -> Result<()> {
    let dir = directory(p)?;
    shell_icon(p, &dir)?;
    links::create(
        p,
        &dir,
        &destination.directory()?,
        destination,
        &env::current_exe()?,
        true,
    )
}

pub fn sync_shortcuts(p: &Profile) -> Result<()> {
    let dir = directory(p)?;
    // A profile update may have committed before refreshing its previously published icon.
    if let Ok(old_origin) = read_bounded(&dir.join("origin"), 1024) {
        if old_origin != origin(p)?.as_bytes() {
            clear_cached_image(&dir)?;
            shell_icon(p, &dir)?;
            links::refresh(&dir);
        }
    }
    for destination in links::Destination::ALL {
        if destination.receipt(&dir).try_exists()? {
            if !dir.join("icon.ico").try_exists()? {
                shell_icon(p, &dir)?;
            }
            links::create(
                p,
                &dir,
                &destination.directory()?,
                destination,
                &env::current_exe()?,
                false,
            )?;
        }
    }
    Ok(())
}

pub fn refresh_shortcuts_after_edit(old: &Profile, new: &Profile) -> Result<()> {
    ensure!(old.id == new.id, "连接标识不一致");
    if origin(old)? != origin(new)? {
        let dir = directory(new)?;
        if dir.try_exists()? {
            clear_cached_image(&dir)?;
            shell_icon(new, &dir)?;
            links::refresh(&dir);
        }
    }
    sync_shortcuts(new)
}

pub fn forget(p: &Profile) -> Result<()> {
    let dir = directory(p)?;
    if !dir.exists() {
        return Ok(());
    }
    for destination in links::Destination::ALL {
        if destination.receipt(&dir).try_exists()? {
            links::forget(p, &dir, &destination.directory()?, destination)?;
        }
    }
    clear_cached_image(&dir)?;
    // Preserve anything else the user put in this cache directory.
    if dir.read_dir()?.next().is_none() {
        fs::remove_dir(dir)?;
    }
    Ok(())
}

fn clear_cached_image(dir: &Path) -> Result<()> {
    for file in ["icon.png", "icon.ico", "origin"] {
        match fs::remove_file(dir.join(file)) {
            Ok(()) => (),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
            Err(e) => return Err(e.into()),
        }
    }
    Ok(())
}
