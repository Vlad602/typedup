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
    candidates(app).into_iter().map(|(path, _)| path).collect()
}

/// `due`, each with its size. Not one the cleanup moved before and the person put back since
/// (`Saved::trashed`, known by path and size).
fn candidates(app: &AppHandle) -> Vec<(PathBuf, u64)> {
    let saved = settings::load(app);
    let Some(days) = saved.delete_after_days else { return Vec::new() };
    if recorder::recording(app) {
        return Vec::new();
    }
    let files = recorder::folders(app).map(|f| typedup_core::folders::recordings(&f)).unwrap_or_default();
    let mut sizes: Vec<(PathBuf, u64)> = Vec::new();
    let found: Vec<(PathBuf, u64)> = files
        .into_iter()
        .filter_map(|path| {
            // Not through a link: it would lead to a file anywhere.
            let meta = std::fs::symlink_metadata(&path).ok().filter(|m| m.is_file())?;
            // When it started: as the list of recordings has it (`recordings.rs`).
            let started = meta.created().or_else(|_| meta.modified()).ok()?.duration_since(UNIX_EPOCH).ok()?;
            sizes.push((path.clone(), meta.len()));
            Some((path, started.as_millis() as u64))
        })
        .collect();
    let mut keep: Vec<PathBuf> = transcription::with_state(app, |s| s.queued.iter().cloned().chain(s.running.clone()).collect());
    keep.extend(
        sizes.iter().filter(|(p, size)| typedup_core::cleanup::was_trashed(p, *size, &saved.trashed)).map(|(p, _)| p.clone()),
    );
    typedup_core::cleanup::old_recordings(&found, days, now_ms(), &keep)
        .into_iter()
        .map(|p| {
            let size = sizes.iter().find(|(q, _)| *q == p).map_or(0, |(_, s)| *s);
            (p, size)
        })
        .collect()
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

fn run(app: &AppHandle) {
    let Some(days) = settings::load(app).delete_after_days else { return };
    if recorder::recording(app) {
        return log::info!("[cleanup] passed over: a recording is going on");
    }
    let due = candidates(app);
    let mut moved: Vec<typedup_core::cleanup::Trashed> = Vec::new();
    let mut refused = None;
    for (audio, size) in &due {
        // The transcript first: a stop then leaves the recording with its audio, still in the list.
        let text = audio.with_extension("txt");
        let has_text = std::fs::symlink_metadata(&text).is_ok_and(|m| m.is_file());
        let done = if has_text { recycle(&text) } else { Ok(()) }.and_then(|_| recycle(audio));
        match done {
            Ok(()) => moved.push((audio.clone(), *size, now_ms())),
            Err(why) => refused = Some(why),
        }
    }
    let count = moved.len();
    if count > 0 {
        let now = now_ms();
        let _ = settings::update(app, |s| {
            s.trashed = typedup_core::cleanup::pruned(std::mem::take(&mut s.trashed), now);
            s.trashed.extend(moved);
        });
    }
    let missed = match refused {
        Some(why) => format!(", {} left where they are ({why})", due.len() - count),
        None => String::new(),
    };
    log::info!("[cleanup] older than {days} days: {count} recording(s) moved to the Recycle Bin{missed}");
    if count > 0 {
        let _ = app.emit("recordings-changed", ());
        let _ = app.emit("settings-changed", ());
    }
}

/// Into the Recycle Bin, never deleted for good. Asked to move a file to a Recycle Bin that cannot take
/// it (none on the drive, switched off, the file bigger than the bin), Windows deletes it for good without
/// a word under FOF_NOCONFIRMATION; so the drive's Recycle Bin is looked at first (`bin_takes`), and a
/// file it might not take is left where it is.
fn recycle(path: &Path) -> Result<(), &'static str> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::UI::Shell::{
        SHFileOperationW, FOF_ALLOWUNDO, FOF_NOCONFIRMATION, FOF_NOERRORUI, FOF_SILENT, FO_DELETE, SHFILEOPSTRUCTW,
    };
    let size = std::fs::symlink_metadata(path).map_err(|_| "not there")?.len();
    bin_takes(path, size)?;
    // A list of paths, each ending in a zero, the list in another.
    let from: Vec<u16> = path.as_os_str().encode_wide().chain([0, 0]).collect();
    let mut operation: SHFILEOPSTRUCTW = unsafe { std::mem::zeroed() };
    operation.wFunc = FO_DELETE;
    operation.pFrom = from.as_ptr();
    operation.fFlags = (FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_NOERRORUI | FOF_SILENT) as u16;
    let result = unsafe { SHFileOperationW(&mut operation) };
    if result == 0 && operation.fAnyOperationsAborted == 0 && std::fs::symlink_metadata(path).is_err() {
        Ok(())
    } else {
        Err("Windows did not move it")
    }
}

/// The Recycle Bin of this file's drive works and has room for it: a fixed drive (a network or removable
/// one has none), Windows answers for its bin, recycling is not switched off (by policy or for the drive),
/// and the file is smaller than the bin's largest size (not set: the 5% of the drive Windows gives by
/// default).
fn bin_takes(path: &Path, size: u64) -> Result<(), &'static str> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{GetDiskFreeSpaceExW, GetDriveTypeW, GetVolumeNameForVolumeMountPointW};
    use windows_sys::Win32::System::Registry::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
    use windows_sys::Win32::UI::Shell::{SHQueryRecycleBinW, SHQUERYRBINFO};
    const DRIVE_FIXED: u32 = 3;
    let Some(root) = path.ancestors().last() else { return Err("no drive") };
    let root: Vec<u16> = root.as_os_str().encode_wide().chain([0]).collect();
    if unsafe { GetDriveTypeW(root.as_ptr()) } != DRIVE_FIXED {
        return Err("not a fixed drive");
    }
    let mut info = SHQUERYRBINFO { cbSize: std::mem::size_of::<SHQUERYRBINFO>() as u32, ..Default::default() };
    if unsafe { SHQueryRecycleBinW(root.as_ptr(), &mut info) } != 0 {
        return Err("no Recycle Bin on the drive");
    }
    let policy = r"Software\Microsoft\Windows\CurrentVersion\Policies\Explorer";
    if [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE].into_iter().any(|key| dword(key, policy, "NoRecycleFiles") == Some(1)) {
        return Err("the Recycle Bin is switched off by policy");
    }
    // The drive's own settings: Software\…\BitBucket\Volume\{volume id}.
    let mut volume = [0u16; 64];
    let mut max = None;
    if unsafe { GetVolumeNameForVolumeMountPointW(root.as_ptr(), volume.as_mut_ptr(), volume.len() as u32) } != 0 {
        let name = String::from_utf16_lossy(&volume[..volume.iter().position(|&c| c == 0).unwrap_or(0)]);
        if let Some(id) = name.find('{').and_then(|a| name[a..].find('}').map(|b| name[a..=a + b].to_string())) {
            let key = format!(r"Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket\Volume\{id}");
            if dword(HKEY_CURRENT_USER, &key, "NukeOnDelete") == Some(1) {
                return Err("the Recycle Bin is switched off for the drive");
            }
            max = dword(HKEY_CURRENT_USER, &key, "MaxCapacity").map(|mb| mb as u64 * 1024 * 1024);
        }
    }
    let max = max.or_else(|| {
        let mut total = 0u64;
        let ok = unsafe { GetDiskFreeSpaceExW(root.as_ptr(), std::ptr::null_mut(), &mut total, std::ptr::null_mut()) } != 0;
        ok.then_some(total / 20)
    });
    match max {
        Some(max) if size < max => Ok(()),
        _ => Err("the file may not fit the Recycle Bin"),
    }
}

/// A DWORD from the registry, or none.
fn dword(key: windows_sys::Win32::System::Registry::HKEY, sub: &str, value: &str) -> Option<u32> {
    use windows_sys::Win32::System::Registry::{RegGetValueW, RRF_RT_REG_DWORD};
    let wide = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<u16>>();
    let (sub, value) = (wide(sub), wide(value));
    let (mut data, mut size) = (0u32, 4u32);
    let result = unsafe {
        RegGetValueW(key, sub.as_ptr(), value.as_ptr(), RRF_RT_REG_DWORD, std::ptr::null_mut(), &mut data as *mut u32 as *mut _, &mut size)
    };
    (result == 0).then_some(data)
}
