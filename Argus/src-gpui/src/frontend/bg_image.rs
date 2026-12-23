// Modified version of Argus (https://github.com/Ray-lea/Argus), added 2026-12-24.
// SPDX-License-Identifier: AGPL-3.0-or-later
//! Dynamic background image loader for portable `./bg/` customization.
use gpui_kit::gpui::{App, Hsla, Image, ImageFormat, ObjectFit, Window, hsla};
use serde::{Deserialize, Serialize};
use std::{
    cell::RefCell,
    fs,
    path::{Path, PathBuf},
    rc::Rc,
    sync::{
        Arc, OnceLock, RwLock,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant, SystemTime},
};

const BG_DIR_NAME: &str = "bg";
const CONFIG_FILE_NAME: &str = "config.json";
const POLL_INTERVAL: Duration = Duration::from_millis(800);

static ACTIVE_CONFIG: OnceLock<RwLock<Option<ActiveThemeConfig>>> = OnceLock::new();
static THEME_EPOCH: AtomicU64 = AtomicU64::new(0);

fn config_slot() -> &'static RwLock<Option<ActiveThemeConfig>> {
    ACTIVE_CONFIG.get_or_init(|| RwLock::new(None))
}

/// Active theme adjustments exposed to `theme::Palette` and `ProductSurface`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(in crate::frontend) struct ActiveThemeConfig {
    pub panel_opacity: f32,
    pub chart_opacity: f32,
}

/// User-editable configuration stored in `<exe_dir>/bg/config.json`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct BgConfig {
    pub enabled: bool,
    pub image: String,
    pub fit: String,
    pub image_opacity: f32,
    pub overlay_opacity: f32,
    pub panel_opacity: f32,
    pub chart_opacity: f32,
    pub rotate_seconds: u64,
}

impl Default for BgConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            image: String::new(),
            fit: "cover".to_owned(),
            image_opacity: 1.0,
            overlay_opacity: 0.42,
            panel_opacity: 0.45,
            chart_opacity: 0.62,
            rotate_seconds: 0,
        }
    }
}

impl BgConfig {
    fn sanitized(mut self) -> Self {
        self.image_opacity = clamp_unit(self.image_opacity, 1.0);
        self.overlay_opacity = clamp_unit(self.overlay_opacity, 0.42);
        self.panel_opacity = clamp_unit(self.panel_opacity, 0.45);
        self.chart_opacity = clamp_unit(self.chart_opacity, 0.62);
        self
    }

    fn object_fit(&self) -> ObjectFit {
        match self.fit.trim().to_ascii_lowercase().as_str() {
            "contain" => ObjectFit::Contain,
            "fill" => ObjectFit::Fill,
            _ => ObjectFit::Cover,
        }
    }

    fn theme_config(&self) -> ActiveThemeConfig {
        ActiveThemeConfig {
            panel_opacity: self.panel_opacity,
            chart_opacity: self.chart_opacity,
        }
    }
}

fn clamp_unit(value: f32, fallback: f32) -> f32 {
    if value.is_finite() {
        value.clamp(0.0, 1.0)
    } else {
        fallback
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct FileStamp {
    len: u64,
    modified: Option<SystemTime>,
}

impl FileStamp {
    fn of(path: &Path) -> Option<Self> {
        let meta = fs::metadata(path).ok()?;
        meta.is_file().then(|| Self {
            len: meta.len(),
            modified: meta.modified().ok(),
        })
    }
}

/// Snapshot passed to `DesktopRoot::render` when a background image is active.
pub(in crate::frontend) struct RenderSnapshot {
    pub image: Arc<Image>,
    pub fit: ObjectFit,
    pub image_opacity: f32,
    pub overlay_opacity: f32,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(in crate::frontend) struct ReloadOutcome {
    pub root_changed: bool,
    pub theme_changed: bool,
}

pub(in crate::frontend) fn is_active() -> bool {
    config_slot()
        .read()
        .ok()
        .is_some_and(|guard| guard.is_some())
}

pub(in crate::frontend) fn active_config() -> Option<ActiveThemeConfig> {
    config_slot().read().ok().and_then(|guard| *guard)
}

pub(in crate::frontend) fn theme_epoch() -> u64 {
    THEME_EPOCH.load(Ordering::Relaxed)
}

pub(in crate::frontend) fn panel_layer_color(dark: bool, opacity: f32) -> Hsla {
    if dark {
        hsla(0.0, 0.0, 0.04, opacity)
    } else {
        hsla(0.0, 0.0, 0.96, opacity)
    }
}

pub(in crate::frontend) fn chart_surface_color(dark: bool, opacity: f32) -> Hsla {
    if dark {
        hsla(0.0, 0.0, 0.05, opacity)
    } else {
        hsla(0.0, 0.0, 0.95, opacity)
    }
}

fn publish_active_config(next: Option<ActiveThemeConfig>) -> bool {
    let Ok(mut guard) = config_slot().write() else {
        return false;
    };
    if *guard == next {
        return false;
    }
    *guard = next;
    THEME_EPOCH.fetch_add(1, Ordering::Relaxed);
    true
}

fn resolve_bg_dir(identifier: &str, create_if_missing: bool) -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let base_exe = if !identifier.is_empty() && argus_service::admin::is_copy(&exe, identifier) {
        argus_service::admin::source(identifier).unwrap_or(exe)
    } else {
        exe
    };
    let exe_dir = base_exe.parent()?;
    let dir = exe_dir.join(BG_DIR_NAME);
    if create_if_missing && !cfg!(test) {
        if !dir.exists() {
            let _ = fs::create_dir_all(&dir);
        }
        let cfg_path = dir.join(CONFIG_FILE_NAME);
        if dir.is_dir() && !cfg_path.exists() {
            if let Ok(json) = serde_json::to_string_pretty(&BgConfig::default()) {
                let _ = fs::write(cfg_path, format!("{json}\n"));
            }
        }
    }
    Some(dir)
}

fn image_format_from_path(path: &Path) -> Option<ImageFormat> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    match ext.as_str() {
        "png" => Some(ImageFormat::Png),
        "jpg" | "jpeg" => Some(ImageFormat::Jpeg),
        "gif" => Some(ImageFormat::Gif),
        "bmp" => Some(ImageFormat::Bmp),
        "webp" => Some(ImageFormat::Webp),
        _ => None,
    }
}

fn collect_image_files(dir: &Path) -> Vec<PathBuf> {
    let Ok(entries) = fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut files: Vec<PathBuf> = entries
        .filter_map(|entry| entry.ok().map(|e| e.path()))
        .filter(|path| path.is_file() && image_format_from_path(path).is_some())
        .collect();
    files.sort_by(|a, b| {
        let an = a
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let bn = b
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        an.cmp(&bn).then_with(|| a.cmp(b))
    });
    files
}

fn select_image_path(dir: &Path, files: &[PathBuf], preferred: &str, index: usize) -> Option<PathBuf> {
    let trimmed = preferred.trim();
    if !trimmed.is_empty() {
        let candidate = dir.join(trimmed);
        if candidate.is_file() && image_format_from_path(&candidate).is_some() {
            return Some(candidate);
        }
        if let Some(found) = files.iter().find(|p| {
            p.file_name()
                .and_then(|s| s.to_str())
                .is_some_and(|name| name.eq_ignore_ascii_case(trimmed))
        }) {
            return Some(found.clone());
        }
    }
    if files.is_empty() {
        None
    } else {
        Some(files[index % files.len()].clone())
    }
}

fn read_config(path: &Path) -> Option<BgConfig> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str::<BgConfig>(&raw)
        .ok()
        .map(BgConfig::sanitized)
}

struct BgLoader {
    dir: Option<PathBuf>,
    config_stamp: Option<FileStamp>,
    config: BgConfig,
    image_files: Vec<PathBuf>,
    current_index: usize,
    last_rotated: Instant,
    last_checked: Instant,
    active_stamp: Option<(PathBuf, FileStamp)>,
    active_image: Option<Arc<Image>>,
}

impl BgLoader {
    fn new(identifier: &str, create_if_missing: bool) -> Self {
        let dir = resolve_bg_dir(identifier, create_if_missing);
        let now = Instant::now();
        let mut loader = Self {
            dir,
            config_stamp: None,
            config: BgConfig::default(),
            image_files: Vec::new(),
            current_index: 0,
            last_rotated: now,
            last_checked: now - POLL_INTERVAL,
            active_stamp: None,
            active_image: None,
        };
        loader.reload_inner(None, None, true);
        loader
    }

    fn snapshot(&self) -> Option<RenderSnapshot> {
        if !self.config.enabled {
            return None;
        }
        Some(RenderSnapshot {
            image: self.active_image.clone()?,
            fit: self.config.object_fit(),
            image_opacity: self.config.image_opacity,
            overlay_opacity: self.config.overlay_opacity,
        })
    }

    fn reload_if_due(&mut self, window: &mut Window, cx: &mut App) -> ReloadOutcome {
        if self.last_checked.elapsed() < POLL_INTERVAL {
            return ReloadOutcome::default();
        }
        self.reload_inner(Some(window), Some(cx), false)
    }

    fn reload_inner(
        &mut self,
        mut window: Option<&mut Window>,
        mut cx: Option<&mut App>,
        force: bool,
    ) -> ReloadOutcome {
        if !force && self.last_checked.elapsed() < POLL_INTERVAL {
            return ReloadOutcome::default();
        }
        self.last_checked = Instant::now();

        let Some(dir) = self.dir.clone() else {
            let theme_changed = publish_active_config(None);
            return ReloadOutcome {
                root_changed: self.clear_image(window.as_deref_mut(), cx.as_deref_mut()),
                theme_changed,
            };
        };

        let mut outcome = ReloadOutcome::default();

        // Reload config.json when modified or removed.
        let cfg_path = dir.join(CONFIG_FILE_NAME);
        let new_cfg_stamp = FileStamp::of(&cfg_path);
        if force || new_cfg_stamp != self.config_stamp {
            self.config_stamp = new_cfg_stamp;
            let next_cfg = new_cfg_stamp
                .and_then(|_| read_config(&cfg_path))
                .unwrap_or_default();
            if next_cfg != self.config {
                self.config = next_cfg;
                outcome.root_changed = true;
            }
        }

        if !self.config.enabled {
            if self.clear_image(window.as_deref_mut(), cx.as_deref_mut()) {
                outcome.root_changed = true;
            }
            if publish_active_config(None) {
                outcome.theme_changed = true;
            }
            return outcome;
        }

        self.image_files = collect_image_files(&dir);
        if self.image_files.is_empty() {
            if self.clear_image(window.as_deref_mut(), cx.as_deref_mut()) {
                outcome.root_changed = true;
            }
            if publish_active_config(None) {
                outcome.theme_changed = true;
            }
            return outcome;
        }

        if self.config.rotate_seconds > 0
            && self.image_files.len() > 1
            && self.config.image.trim().is_empty()
            && self.last_rotated.elapsed() >= Duration::from_secs(self.config.rotate_seconds)
        {
            self.current_index = (self.current_index + 1) % self.image_files.len();
            self.last_rotated = Instant::now();
        } else if self.current_index >= self.image_files.len() {
            self.current_index = 0;
        }

        let Some(target_path) = select_image_path(
            &dir,
            &self.image_files,
            &self.config.image,
            self.current_index,
        ) else {
            return outcome;
        };

        let Some(target_stamp) = FileStamp::of(&target_path) else {
            return outcome;
        };

        let needs_image_load = self
            .active_stamp
            .as_ref()
            .is_none_or(|(p, s)| p != &target_path || *s != target_stamp);

        if needs_image_load {
            if let Some(format) = image_format_from_path(&target_path)
                && let Ok(bytes) = fs::read(&target_path)
                && !bytes.is_empty()
            {
                let next_image = Arc::new(Image::from_bytes(format, bytes));
                self.replace_image(next_image, window.as_deref_mut(), cx.as_deref_mut());
                self.active_stamp = Some((target_path, target_stamp));
                outcome.root_changed = true;
            }
        }

        let active_cfg = self
            .active_image
            .is_some()
            .then(|| self.config.theme_config());
        if publish_active_config(active_cfg) {
            outcome.theme_changed = true;
        }

        outcome
    }

    fn clear_image(&mut self, window: Option<&mut Window>, cx: Option<&mut App>) -> bool {
        self.active_stamp = None;
        let Some(old) = self.active_image.take() else {
            return false;
        };
        drop_old_image(old, window, cx);
        true
    }

    fn replace_image(
        &mut self,
        next: Arc<Image>,
        window: Option<&mut Window>,
        cx: Option<&mut App>,
    ) {
        if let Some(old) = self.active_image.replace(next) {
            drop_old_image(old, window, cx);
        }
    }
}

fn drop_old_image(image: Arc<Image>, window: Option<&mut Window>, cx: Option<&mut App>) {
    if let (Some(window), Some(cx)) = (window, cx) {
        let rendered = image.clone().get_render_image(window, cx);
        image.remove_asset(cx);
        if let Some(rendered) = rendered {
            cx.drop_image(rendered, Some(window));
        }
    }
}

/// Shared handle between `Desktop` (polling) and `DesktopRoot` (rendering).
#[derive(Clone)]
pub(in crate::frontend) struct SharedBg {
    inner: Rc<RefCell<BgLoader>>,
}

impl SharedBg {
    pub fn init(identifier: &str, create_if_missing: bool) -> Self {
        Self {
            inner: Rc::new(RefCell::new(BgLoader::new(identifier, create_if_missing))),
        }
    }

    pub fn snapshot(&self) -> Option<RenderSnapshot> {
        self.inner.borrow().snapshot()
    }

    pub fn poll_if_due(&self, window: &mut Window, cx: &mut App) -> ReloadOutcome {
        self.inner.borrow_mut().reload_if_due(window, cx)
    }
}

#[cfg(test)]
mod tests {
    use super::{BgConfig, image_format_from_path, select_image_path};
    use gpui_kit::gpui::ImageFormat;
    use std::path::{Path, PathBuf};

    #[test]
    fn config_defaults_and_clamping() {
        let cfg: BgConfig = serde_json::from_str(r#"{"image_opacity": 2.5, "overlay_opacity": -0.2}"#)
            .unwrap();
        let clean = cfg.sanitized();
        assert_eq!(clean.image_opacity, 1.0);
        assert_eq!(clean.overlay_opacity, 0.0);
        assert_eq!(clean.panel_opacity, 0.45);
        assert!(clean.enabled);
    }

    #[test]
    fn supported_extensions_map_to_formats() {
        assert_eq!(
            image_format_from_path(Path::new("wall.PNG")),
            Some(ImageFormat::Png)
        );
        assert_eq!(
            image_format_from_path(Path::new("wall.jpg")),
            Some(ImageFormat::Jpeg)
        );
        assert_eq!(
            image_format_from_path(Path::new("wall.webp")),
            Some(ImageFormat::Webp)
        );
        assert_eq!(image_format_from_path(Path::new("wall.avif")), None);
    }

    #[test]
    fn select_falls_back_to_index_when_preferred_missing() {
        let dir = Path::new("bg");
        let files = vec![PathBuf::from("bg/a.png"), PathBuf::from("bg/b.jpg")];
        assert_eq!(
            select_image_path(dir, &files, "missing.png", 1),
            Some(PathBuf::from("bg/b.jpg"))
        );
        assert_eq!(
            select_image_path(dir, &files, "a.png", 1),
            Some(PathBuf::from("bg/a.png"))
        );
    }
}
