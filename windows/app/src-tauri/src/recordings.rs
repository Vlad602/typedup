//! The list of recordings in the main window (= the Mac's "Recent recordings"): what is in the
//! Recordings folders (the one in use and every one used before, `recorder::folders`), newest first,
//! each with its length and where its transcript is. No list of its own beside the files (the Mac's
//! `recordings.json`): the folders are the list. Told of changes by the
//! "recordings-changed" event (`transcription.rs`).

use std::path::{Path, PathBuf};

use serde::Serialize;
use tauri::{AppHandle, Manager};
use typedup_core::language::{fill, tr};
use typedup_core::meetings::Meeting;

use crate::models;
use crate::recorder;
use crate::transcription::{self, Model};

#[derive(Serialize)]
pub struct Listing {
    /// The line above the list while speech recognition is not there yet.
    model: Option<String>,
    model_retry: bool,
    model_ready: bool,
    rows: Vec<Row>,
}

#[derive(Serialize)]
pub struct Row {
    path: String,
    name: String,
    /// When it started, in milliseconds since 1970 (the window shows it in local time).
    started: u64,
    seconds: f64,
    /// "done", "running", "queued", "failed" or "none" (left for "Transcribe").
    transcript: &'static str,
    /// The running one's percent, once the worker has told it.
    progress: Option<u8>,
}

/// Async: off the window's thread, as it opens every recording.
#[tauri::command]
pub async fn recordings(app: AppHandle) -> Listing {
    // The files are read before the queue's state is taken: its lock is not held over the disk.
    let found = recorder::folders(&app).map(|f| typedup_core::meetings::scan(&f)).unwrap_or_default();
    transcription::with_state(&app, |state| {
        let rows = found
            .into_iter()
            .map(|Meeting { path, name, started, seconds, transcript: done }| {
                let transcript = if done {
                    "done"
                } else if state.running.as_ref() == Some(&path) {
                    "running"
                } else if state.failed.contains(&path) {
                    "failed"
                } else if state.queued.contains(&path) {
                    "queued"
                } else {
                    "none"
                };
                let progress = if transcript == "running" { state.progress } else { None };
                Row { progress, name, path: path.to_string_lossy().into_owned(), started, seconds, transcript }
            })
            .collect();
        let model = match state.model {
            Model::Checking => Some(tr("Getting speech recognition ready…").to_string()),
            Model::Downloading(percent) => {
                Some(fill("Downloading speech recognition: {}% of {} MB", &[&percent, &(models::BYTES / 1_000_000)]))
            }
            Model::Missing => Some(tr("Speech recognition isn’t downloaded yet. No internet?").to_string()),
            Model::Ready => None,
        };
        Listing { model, model_retry: state.model == Model::Missing, model_ready: state.model == Model::Ready, rows }
    })
}

#[tauri::command]
pub fn open_transcript(app: AppHandle, path: String) -> Result<(), String> {
    let text = recording(&app, &path)?.with_extension("txt");
    if !text.is_file() {
        return Err(format!("no transcript: {}", text.display()));
    }
    open(&text)
}

/// The transcript's text, for "Copy text" (the window puts it on the clipboard with a heading).
#[tauri::command]
pub fn transcript_text(app: AppHandle, path: String) -> Result<String, String> {
    let text = recording(&app, &path)?.with_extension("txt");
    // Not through a link: one placed next to the recording would hand any file to the clipboard.
    if !std::fs::symlink_metadata(&text).is_ok_and(|m| m.is_file()) {
        return Err(format!("no transcript: {}", text.display()));
    }
    std::fs::read_to_string(&text).map_err(|e| format!("{}: {e}", text.display()))
}

/// "Export…": the transcript as Markdown, SRT or VTT (`typedup_core::export`) where Windows' own save
/// dialog says, in the format picked in its "Save as type" list. `heading`: the line "Copy text" puts
/// under the name. The file's name when saved, none when cancelled.
#[tauri::command]
pub async fn export_transcript(app: AppHandle, path: String, heading: String) -> Result<Option<String>, String> {
    use typedup_core::export::{render, Format, FORMATS};
    let text = transcript_text(app.clone(), path.clone())?;
    let name = recording(&app, &path)?.file_stem().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let owner = app.get_webview_window("main").and_then(|w| w.hwnd().ok()).map(|h| h.0 as isize);
    let offered = format!("{name}.{}", FORMATS[0].1);
    let picked = std::thread::spawn(move || crate::diagnostics::pick_file(owner, tr("Export"), &offered, FORMATS[0].1, &FORMATS))
        .join()
        .map_err(|_| "the save dialog failed")?;
    let Some(file) = picked else { return Ok(None) };
    let format = Format::of(&file.extension().map(|e| e.to_string_lossy().into_owned()).unwrap_or_default());
    // Whole or not at all, as the transcript itself is saved: written beside it under a name of our
    // own, which `create_new` refuses to take from a file that is already there.
    let mut part = file.clone().into_os_string();
    part.push(format!(".{}.typedup-part", std::process::id()));
    let saved = (|| -> std::io::Result<()> {
        use std::io::Write;
        let mut to = std::fs::OpenOptions::new().write(true).create_new(true).open(&part)?;
        // Ours from here on: taken away again if the rest fails.
        let written = to.write_all(render(format, &name, &heading, &text).as_bytes());
        drop(to);
        written.and_then(|_| std::fs::rename(&part, &file)).inspect_err(|_| {
            let _ = std::fs::remove_file(&part);
        })
    })();
    saved.map_err(|e| {
        log::error!("[export] not saved: {e}");
        e.to_string()
    })?;
    log::info!("[export] saved as {format:?}");
    Ok(file.file_name().map(|n| n.to_string_lossy().into_owned()))
}

#[tauri::command]
pub fn retry_transcript(app: AppHandle, path: String) -> Result<(), String> {
    transcription::retry(&app, &recording(&app, &path)?);
    Ok(())
}

/// "Stop transcribing" on a running or waiting one.
#[tauri::command]
pub fn stop_transcript(app: AppHandle, path: String) -> Result<(), String> {
    transcription::stop(&app, &recording(&app, &path)?);
    Ok(())
}

#[tauri::command]
pub fn retry_model(app: AppHandle) {
    transcription::retry_model(&app);
}

#[tauri::command]
pub fn open_recordings_folder(app: AppHandle) -> Result<(), String> {
    let folder = recorder::folder(&app)?;
    std::fs::create_dir_all(&folder).map_err(|e| e.to_string())?;
    open(&folder)
}

/// A path the window gave back: only a recording in one of the Recordings folders.
fn recording(app: &AppHandle, path: &str) -> Result<PathBuf, String> {
    let path = PathBuf::from(path);
    let ours = typedup_core::folders::holds(&recorder::folders(app)?, &path);
    // Not through a link: `is_file` would follow one placed in the folder to a file anywhere.
    let real_file = std::fs::symlink_metadata(&path).is_ok_and(|m| m.is_file());
    if ours && real_file { Ok(path) } else { Err(format!("not a recording: {}", path.display())) }
}

/// As a double-click in File Explorer: a transcript in its text editor, a folder in a window.
pub fn open(path: &Path) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::UI::Shell::ShellExecuteW;
    use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
    let wide: Vec<u16> = path.as_os_str().encode_wide().chain([0]).collect();
    let verb: Vec<u16> = "open\0".encode_utf16().collect();
    let done = unsafe {
        ShellExecuteW(std::ptr::null_mut(), verb.as_ptr(), wide.as_ptr(), std::ptr::null(), std::ptr::null(), SW_SHOWNORMAL)
    };
    // Above 32 is success (the old WinExec rule ShellExecute keeps).
    if done as usize > 32 { Ok(()) } else { Err(format!("{} did not open ({})", path.display(), done as usize)) }
}
