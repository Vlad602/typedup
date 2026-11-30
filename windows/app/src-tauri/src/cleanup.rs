//! "Delete old recordings" (Settings; the Mac's `AppState.cleanUpOldRecordings`): at the start and then
//! every hour, the recordings older than the chosen age go to the Recycle Bin with their transcripts.
//! Never removed for good, never while a recording is going on (held after the call went quiet too),
//! never one being transcribed or waiting for it, and only recordings the app made: an `.m4a` in its
//! Recordings folders named as `recorder.rs` names them (`typedup_core::folders::app_named`), with the
//! `.txt` beside it. Any other file in a folder the person chose is never touched. Which ones:
//! `typedup_core::cleanup::old_recordings`.

use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use tauri::{AppHandle, Emitter};

use crate::{recorder, settings, transcription};

const EVERY: Duration = Duration::from_secs(3600);

pub fn start(app: &AppHandle) {
    let app = app.clone();
    std::thread::spawn(move || loop {
        run(&app);
        std::thread::sleep(EVERY);
    });
}

/// The recordings that would go now (Settings says how many); none while off or recording.
pub fn due(app: &AppHandle) -> Vec<PathBuf> {
    let Some(days) = settings::load(app).delete_after_days else { return Vec::new() };
    if recorder::recording(app) {
        return Vec::new();
    }
    let files = recorder::folders(app).map(|f| typedup_core::folders::recordings(&f)).unwrap_or_default();
    let found: Vec<(PathBuf, u64)> = files
        .into_iter()
        .filter_map(|path| {
            // Not through a link: it would lead to a file anywhere.
            let meta = std::fs::symlink_metadata(&path).ok().filter(|m| m.is_file())?;
            // When it started: as the list of recordings has it (`recordings.rs`).
            let started = meta.created().or_else(|_| meta.modified()).ok()?.duration_since(UNIX_EPOCH).ok()?;
            Some((path, started.as_millis() as u64))
        })
        .collect();
    let keep: Vec<PathBuf> = transcription::with_state(app, |s| s.queued.iter().cloned().chain(s.running.clone()).collect());
    let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
    typedup_core::cleanup::old_recordings(&found, days, now, &keep)
}

fn run(app: &AppHandle) {
    let Some(days) = settings::load(app).delete_after_days else { return };
    if recorder::recording(app) {
        return log::info!("[cleanup] passed over: a recording is going on");
    }
    let due = due(app);
    let mut moved = 0;
    for audio in &due {
        if recycle(audio) {
            moved += 1;
            let text = audio.with_extension("txt");
            if std::fs::symlink_metadata(&text).is_ok_and(|m| m.is_file()) && !recycle(&text) {
                log::warn!("[cleanup] a transcript did not go to the Recycle Bin");
            }
        }
    }
    let missed = if due.len() > moved { format!(", {} could not be", due.len() - moved) } else { String::new() };
    log::info!("[cleanup] older than {days} days: {moved} recording(s) moved to the Recycle Bin{missed}");
    if moved > 0 {
        let _ = app.emit("recordings-changed", ());
        let _ = app.emit("settings-changed", ());
    }
}

/// Into the Recycle Bin, never deleted for good: only from a fixed drive (a network or removable one
/// has no Recycle Bin, and there "undo" would be a plain delete), and Windows is asked to warn rather
/// than delete for good (a drive whose Recycle Bin is switched off). True when the file is gone.
fn recycle(path: &Path) -> bool {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::GetDriveTypeW;
    use windows_sys::Win32::UI::Shell::{
        SHFileOperationW, FOF_ALLOWUNDO, FOF_NOCONFIRMATION, FOF_NOERRORUI, FOF_SILENT, FOF_WANTNUKEWARNING, FO_DELETE,
        SHFILEOPSTRUCTW,
    };
    const DRIVE_FIXED: u32 = 3;
    let Some(root) = path.ancestors().last() else { return false };
    let root: Vec<u16> = root.as_os_str().encode_wide().chain([0]).collect();
    if unsafe { GetDriveTypeW(root.as_ptr()) } != DRIVE_FIXED {
        return false;
    }
    // A list of paths, each ending in a zero, the list in another.
    let from: Vec<u16> = path.as_os_str().encode_wide().chain([0, 0]).collect();
    let mut operation: SHFILEOPSTRUCTW = unsafe { std::mem::zeroed() };
    operation.wFunc = FO_DELETE;
    operation.pFrom = from.as_ptr();
    operation.fFlags = (FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_NOERRORUI | FOF_SILENT | FOF_WANTNUKEWARNING) as u16;
    let result = unsafe { SHFileOperationW(&mut operation) };
    result == 0 && operation.fAnyOperationsAborted == 0 && std::fs::symlink_metadata(path).is_err()
}
