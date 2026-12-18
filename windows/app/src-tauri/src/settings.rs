//! Settings: the window, what it shows, and what is kept between launches (`settings.json` in the
//! app's own folder). "Open at login" is not kept here — Windows' sign-in list is the answer.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter, Manager, WebviewUrl, WebviewWindowBuilder};
use tauri_plugin_autostart::ManagerExt;
use typedup_core::language::tr;

use crate::updates::{self, Line, Updates};

#[derive(Serialize, Deserialize)]
#[serde(default)]
pub struct Saved {
    pub update_automatically: bool,
    /// Calls are recorded by themselves (the Mac's `autoCapture`); the switch is in the main window.
    pub auto_capture: bool,
    /// Chosen in Settings; none — the default folder (`recorder::folder`).
    pub recordings_folder: Option<PathBuf>,
    /// Chosen folders changed away from: what was recorded there stays in the list. The default folder
    /// is always looked in, so it is not kept here. Missing in a file from 0.1.0/0.1.1: none.
    pub past_folders: Vec<PathBuf>,
    /// The microphone's endpoint id, chosen in Settings; none — the system default (`microphone.rs`).
    pub microphone: Option<String>,
    /// A finished recording is transcribed by itself, and the start's "left over" ones too (the Mac's
    /// `autoTranscribe`). Off: each waits for "Transcribe" in its row.
    pub auto_transcribe: bool,
    /// Finished while `auto_transcribe` was off: not queued by the start's scan once it is back on, only
    /// by "Transcribe" (the Mac's `Recording.transcribeWhenAsked`). Gone files are dropped as it grows.
    pub transcribe_when_asked: Vec<PathBuf>,
    /// "Transcribe" (or "Retry") clicked and no transcript yet: queued again at the next start even with
    /// `auto_transcribe` off, so a quit before its turn loses nothing. Done or gone ones are dropped then.
    pub transcribe_requested: Vec<PathBuf>,
    /// "Delete old recordings": older than this many days go to the Recycle Bin (`cleanup.rs`); none = off.
    pub delete_after_days: Option<u32>,
    /// What "Delete old recordings" moved to the Recycle Bin (`typedup_core::cleanup::Trashed`): a file
    /// put back from there is not moved again. Forgotten after `cleanup::REMEMBER_DAYS`.
    pub trashed: Vec<typedup_core::cleanup::Trashed>,
    /// "Vocabulary": names and terms as typed, given to Whisper as its prompt (`sides::prompt`).
    pub vocabulary: String,
    /// "Transcribe on the graphics chip": speech recognition may run on graphics built into the processor when
    /// there is no separate card (`worker.rs`). Off until switched on: not measured on enough computers.
    pub built_in_graphics: bool,
    /// The app's language (`typedup_core::language::LANGUAGES`), chosen in Settings; none — Windows' own.
    pub language: Option<String>,
}

impl Default for Saved {
    fn default() -> Self {
        Saved {
            update_automatically: true,
            auto_capture: true,
            recordings_folder: None,
            past_folders: Vec::new(),
            microphone: None,
            auto_transcribe: true,
            transcribe_when_asked: Vec::new(),
            transcribe_requested: Vec::new(),
            delete_after_days: None,
            trashed: Vec::new(),
            vocabulary: String::new(),
            built_in_graphics: false,
            language: None,
        }
    }
}

fn path(app: &AppHandle) -> tauri::Result<std::path::PathBuf> {
    Ok(app.path().app_config_dir()?.join("settings.json"))
}

/// What was saved, or the defaults (first launch, or a file that does not read).
pub fn load(app: &AppHandle) -> Saved {
    read(app).unwrap_or_default()
}

/// What was saved; the defaults only when there is no file yet. A file that is there but does not read
/// (held a moment by an antivirus, say) is an error, not the defaults.
fn read(app: &AppHandle) -> Result<Saved, String> {
    read_at(&path(app).map_err(|e| e.to_string())?)
}

/// The same from a settings file found without the app (`meetings.rs`).
pub fn read_at(p: &Path) -> Result<Saved, String> {
    match std::fs::read(p) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Saved::default()),
        Err(e) => Err(e.to_string()),
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(|e| e.to_string()),
    }
}

/// Changes the settings: load, change, save under one lock, so the recorder's thread and the window
/// never write over each other's change. The only way the file is written.
pub fn update(app: &AppHandle, change: impl FnOnce(&mut Saved)) -> Result<(), String> {
    static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _held = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    // A file that does not read is never written over with the defaults (the folder, the folders before
    // and what the cleanup trashed would be lost): tried once more, then the change is refused.
    let mut saved = read(app).or_else(|_| {
        std::thread::sleep(std::time::Duration::from_millis(500));
        read(app)
    }).map_err(|e| {
        log::error!("[settings] not changed: settings.json is there but does not read ({e})");
        format!("the settings did not read: {e}")
    })?;
    change(&mut saved);
    save(app, &saved)
}

fn save(app: &AppHandle, saved: &Saved) -> Result<(), String> {
    let p = path(app).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(p.parent().unwrap()).map_err(|e| e.to_string())?;
    // Whole or not at all: a half-written file would read as the defaults (the folder forgotten).
    let part = p.with_extension("json.part");
    std::fs::write(&part, serde_json::to_vec_pretty(saved).unwrap()).and_then(|_| std::fs::rename(&part, &p)).map_err(|e| e.to_string())
}

pub fn show(app: &AppHandle) {
    if let Some(window) = app.get_webview_window("settings") {
        let _ = window.show();
        let _ = window.unminimize();
        let _ = window.set_focus();
        return;
    }
    if let Err(error) = WebviewWindowBuilder::new(app, "settings", WebviewUrl::App("settings.html".into()))
        .title(tr("Typed Up Settings"))
        .inner_size(520.0, 640.0)
        .resizable(false)
        .maximizable(false)
        .build()
    {
        log::error!("[settings] the window did not open: {error}");
    }
}

#[derive(Serialize)]
pub struct View {
    version: String,
    open_at_login: bool,
    update_automatically: bool,
    update: Line,
    recordings_folder: String,
    /// A folder of one's own is chosen: "Use Default" is offered.
    own_folder: bool,
    /// The speech model's row: read from the queue's state, the model itself is never loaded here.
    speech_model: crate::models::Line,
    auto_transcribe: bool,
    /// "Delete old recordings": the age in days, or none (off).
    delete_after_days: Option<u32>,
    /// How many recordings are that old now (0 while off).
    delete_due_now: usize,
    vocabulary: String,
    /// "Transcribe on the graphics chip"; none in a build that never runs on a graphics card (Arm64): no switch.
    built_in_graphics: Option<bool>,
    /// The language chosen; none — the same as Windows.
    language: Option<String>,
}

#[tauri::command]
pub fn settings(app: AppHandle) -> View {
    let updates = app.state::<Updates>();
    let saved = load(&app);
    View {
        version: app.package_info().version.to_string(),
        open_at_login: app.autolaunch().is_enabled().unwrap_or(false),
        update_automatically: updates.automatic(),
        update: updates.line(crate::updates::waits_for(&app)),
        recordings_folder: crate::recorder::folder(&app).map(|f| f.display().to_string()).unwrap_or_default(),
        own_folder: saved.recordings_folder.is_some(),
        speech_model: crate::models::line(crate::transcription::with_state(&app, |s| s.model)),
        auto_transcribe: saved.auto_transcribe,
        delete_after_days: saved.delete_after_days,
        delete_due_now: crate::cleanup::due(&app).len(),
        vocabulary: saved.vocabulary,
        built_in_graphics: cfg!(target_arch = "x86_64").then_some(saved.built_in_graphics),
        language: saved.language,
    }
}

/// "Transcribe automatically": from the next recording on (one going on now is left as it is).
#[tauri::command]
pub fn set_auto_transcribe(app: AppHandle, on: bool) -> Result<(), String> {
    log::info!("[settings] transcribe automatically: {on}");
    update(&app, |s| s.auto_transcribe = on)
}

/// "Vocabulary": for transcriptions that start from now on. The words stay out of the log.
#[tauri::command]
pub fn set_vocabulary(app: AppHandle, text: String) -> Result<(), String> {
    log::info!("[settings] vocabulary: {} words", typedup_core::sides::prompt(&text).split(", ").filter(|w| !w.is_empty()).count());
    update(&app, |s| s.vocabulary = text)
}

/// "Transcribe on the graphics chip": for transcriptions that start from now on.
#[tauri::command]
pub fn set_built_in_graphics(app: AppHandle, on: bool) -> Result<(), String> {
    log::info!("[settings] transcribe on the graphics chip: {on}");
    update(&app, |s| s.built_in_graphics = on)
}

/// "Delete old recordings": none = off, otherwise one of the ages offered (`typedup_core::cleanup::AGES`).
#[tauri::command]
pub fn set_delete_after_days(app: AppHandle, days: Option<u32>) -> Result<(), String> {
    if days.is_some_and(|d| !typedup_core::cleanup::AGES.contains(&d)) {
        return Err(format!("not an age offered: {days:?}"));
    }
    log::info!("[settings] delete old recordings: {}", days.map_or("off".into(), |d| format!("after {d} days")));
    update(&app, |s| s.delete_after_days = days)?;
    let _ = app.emit("settings-changed", ());
    Ok(())
}

/// What the windows need to speak the language in use (ui/language.js).
#[derive(Serialize)]
pub struct Language {
    code: &'static str,
    words: serde_json::Map<String, serde_json::Value>,
}

#[tauri::command]
pub fn language() -> Language {
    Language { code: typedup_core::language::current(), words: typedup_core::language::words() }
}

/// The language saved, or Windows' own, from now on.
pub fn choose_language(app: &AppHandle) {
    let windows = unsafe { windows_sys::Win32::Globalization::GetUserDefaultUILanguage() };
    typedup_core::language::choose(load(app).language.as_deref(), windows);
}

/// "Language": at once, everywhere: the windows load afresh, the tray gets its menu again.
#[tauri::command]
pub fn set_language(app: AppHandle, language: Option<String>) -> Result<(), String> {
    if language.as_deref().is_some_and(|l| !typedup_core::language::LANGUAGES.contains(&l)) {
        return Err(format!("not a language offered: {language:?}"));
    }
    log::info!("[settings] language: {}", language.as_deref().unwrap_or("the same as Windows"));
    update(&app, |s| s.language = language)?;
    choose_language(&app);
    if let Some(tray) = app.tray_by_id("main") {
        let _ = tray.set_menu(Some(crate::tray_menu(&app).map_err(|e| e.to_string())?));
    }
    if let Some(window) = app.get_webview_window("settings") {
        let _ = window.set_title(tr("Typed Up Settings"));
    }
    crate::detect::refresh(&app); // the tray's tooltip
    let _ = app.emit("language-changed", ());
    Ok(())
}

#[tauri::command]
pub fn set_open_at_login(app: AppHandle, on: bool) -> Result<(), String> {
    log::info!("[settings] open at login: {on}");
    let autolaunch = app.autolaunch();
    if on { autolaunch.enable() } else { autolaunch.disable() }.map_err(|e| e.to_string())
}

#[tauri::command]
pub fn set_update_automatically(app: AppHandle, on: bool) -> Result<(), String> {
    log::info!("[settings] update automatically: {on}");
    update(&app, |s| s.update_automatically = on)?;
    app.state::<Updates>().set_automatic(on);
    Ok(())
}

/// The main window's "Auto-capture meetings": from the next call on (a call going on is left as it is).
#[tauri::command]
pub fn set_auto_capture(app: AppHandle, on: bool) -> Result<(), String> {
    log::info!("[settings] auto-capture: {on}");
    update(&app, |s| s.auto_capture = on)?;
    crate::detect::refresh(&app);
    Ok(())
}

/// The updates line's button. Off the window's thread: a check waits on the network.
#[tauri::command]
pub fn update_action(app: AppHandle, action: String) {
    std::thread::spawn(move || match action.as_str() {
        "check" => updates::check_now(&app),
        "restart" => updates::install_now(&app, false),
        _ => {}
    });
}

/// Async on purpose: a window made from a synchronous command stays blank on Windows (WebView2 waits
/// for the very thread the command holds).
#[tauri::command]
pub async fn open_settings(app: AppHandle) {
    show(&app);
}

/// "Change…" by the recordings folder: Windows' own folder picker. New recordings go there; those
/// made before stay where they are and in the list (`Saved::past_folders`).
#[tauri::command]
pub async fn choose_recordings_folder(app: AppHandle) -> Result<(), String> {
    let start = crate::recorder::folder(&app)?;
    // The picker runs on a thread of its own, owned by the Settings window (so it stays in front of it).
    let owner = app.get_webview_window("settings").and_then(|w| w.hwnd().ok()).map(|h| h.0 as isize);
    let picked = std::thread::spawn(move || pick_folder(owner, &start)).join().map_err(|_| "the folder picker failed")?;
    let Some(folder) = picked else { return Ok(()) }; // cancelled
    // A folder the app cannot write to would lose the next call: tried now, said now.
    let probe = folder.join(".typedup-check");
    std::fs::write(&probe, b"").and_then(|_| std::fs::remove_file(&probe)).map_err(|e| {
        log::warn!("[settings] the chosen folder is refused: {e}"); // no path: the diagnostics hold none
        format!("{}: {e}", folder.display())
    })?;
    set_folder(&app, Some(folder))
}

/// "Use Default": back to the app's own folder.
#[tauri::command]
pub fn use_default_folder(app: AppHandle) -> Result<(), String> {
    set_folder(&app, None)
}

fn set_folder(app: &AppHandle, folder: Option<PathBuf>) -> Result<(), String> {
    log::info!("[settings] recordings folder: {}", if folder.is_some() { "one of the person's own" } else { "the default" });
    update(app, |s| {
        s.past_folders = typedup_core::folders::distinct(s.past_folders.drain(..).chain(s.recordings_folder.take()));
        s.recordings_folder = folder;
    })?;
    let _ = app.emit("settings-changed", ());
    let _ = app.emit("recordings-changed", ());
    Ok(())
}

#[cfg(test)]
mod tests {
    /// A settings file written by 0.1.0/0.1.1 (no `past_folders`) still reads, the folder kept.
    #[test]
    fn a_settings_file_from_before_still_loads() {
        let json = r#"{"update_automatically":false,"auto_capture":true,"recordings_folder":"D:\\Calls"}"#;
        let saved: super::Saved = serde_json::from_str(json).unwrap();
        assert!(!saved.update_automatically);
        assert_eq!(saved.recordings_folder, Some(r"D:\Calls".into()));
        assert!(saved.past_folders.is_empty());
        // Settings added since keep their defaults: transcribed by itself, nothing deleted.
        assert!(saved.auto_transcribe);
        assert!(saved.transcribe_when_asked.is_empty());
        assert_eq!(saved.delete_after_days, None);
        assert!(saved.transcribe_requested.is_empty() && saved.trashed.is_empty());
    }
}

/// None when cancelled.
fn pick_folder(owner: Option<isize>, start: &Path) -> Option<PathBuf> {
    use std::os::windows::ffi::{OsStrExt, OsStringExt};
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::HWND;
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoTaskMemFree, IBindCtx, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED,
        COINIT_DISABLE_OLE1DDE,
    };
    use windows::Win32::UI::Shell::{
        FileOpenDialog, IFileOpenDialog, IShellItem, SHCreateItemFromParsingName, FOS_FORCEFILESYSTEM, FOS_PICKFOLDERS,
        SIGDN_FILESYSPATH,
    };
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE).ok().ok()?;
        let dialog: IFileOpenDialog = CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER).ok()?;
        dialog.SetOptions(dialog.GetOptions().ok()? | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM).ok()?;
        let _ = dialog.SetTitle(&windows::core::HSTRING::from(tr("Recordings folder")));
        let wide: Vec<u16> = start.as_os_str().encode_wide().chain([0]).collect();
        if let Ok(item) = SHCreateItemFromParsingName::<_, _, IShellItem>(PCWSTR(wide.as_ptr()), None::<&IBindCtx>) {
            let _ = dialog.SetFolder(&item);
        }
        dialog.Show(owner.map(|h| HWND(h as *mut _))).ok()?; // an error is "Cancel"
        let text = dialog.GetResult().ok()?.GetDisplayName(SIGDN_FILESYSPATH).ok()?;
        let path = PathBuf::from(std::ffi::OsString::from_wide(text.as_wide()));
        CoTaskMemFree(Some(text.0 as *const _));
        Some(path)
    }
}
