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
        match recycle_recording(audio) {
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

/// The recording's files (its transcript, if any, then its audio) to the Recycle Bin, only when every
/// one of them is checked first (`checked`): one that is not leaves all of them where they are, so a
/// recording never loses its transcript alone (it would be transcribed again, and trashed again).
fn recycle_recording(audio: &Path) -> Result<(), &'static str> {
    let text = audio.with_extension("txt");
    let has_text = std::fs::symlink_metadata(&text).is_ok_and(|m| m.is_file());
    let files: Vec<Checked> = [has_text.then_some(text.as_path()), Some(audio)]
        .into_iter()
        .flatten()
        .map(checked)
        .collect::<Result<_, _>>()?;
    files.iter().try_for_each(recycle)
}

/// A listed file the Recycle Bin of its real volume will take: the file itself (not a link, one name
/// only), where Windows says it is (`folders::same_place`), on a drive with a letter whose bin is asked.
struct Checked {
    path: PathBuf,
}

/// Where the file really is and whether that volume's Recycle Bin works and has room for it. Asked to
/// move a file to a Recycle Bin that cannot take it (none on the volume, switched off, the file bigger
/// than the bin), Windows deletes it for good without a word under FOF_NOCONFIRMATION; so every doubt is
/// a refusal: the file stays where it is.
fn checked(path: &Path) -> Result<Checked, &'static str> {
    use std::os::windows::fs::OpenOptionsExt;
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Storage::FileSystem::{
        GetDiskFreeSpaceExW, GetDriveTypeW, GetFileInformationByHandle, GetFinalPathNameByHandleW,
        GetVolumePathNamesForVolumeNameW, BY_HANDLE_FILE_INFORMATION, FILE_ATTRIBUTE_REPARSE_POINT,
        FILE_FLAG_OPEN_REPARSE_POINT, VOLUME_NAME_DOS, VOLUME_NAME_GUID,
    };
    use windows_sys::Win32::System::Registry::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
    use windows_sys::Win32::UI::Shell::{SHQueryRecycleBinW, SHQUERYRBINFO};
    const DRIVE_FIXED: u32 = 3;
    const FILE_READ_ATTRIBUTES: u32 = 0x80;
    const SHARE_ALL: u32 = 0x1 | 0x2 | 0x4; // read, write, delete: nobody else is kept out meanwhile
    let wide = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<u16>>();

    // The entry itself, not where a link would lead: a link named like a recording never moves its target.
    let file = std::fs::OpenOptions::new()
        .access_mode(FILE_READ_ATTRIBUTES)
        .share_mode(SHARE_ALL)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)
        .map_err(|_| "the file did not open")?;
    let mut about: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    if unsafe { GetFileInformationByHandle(file.as_raw_handle() as _, &mut about) } == 0 {
        return Err("the file did not open");
    }
    if about.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
        return Err("a link, not a recording");
    }
    if about.nNumberOfLinks > 1 {
        return Err("the file has other names too");
    }
    let final_path = |flags| {
        let mut buf = vec![0u16; 2048];
        let n = unsafe { GetFinalPathNameByHandleW(file.as_raw_handle() as _, buf.as_mut_ptr(), buf.len() as u32, flags) } as usize;
        (n > 0 && n < buf.len()).then(|| String::from_utf16_lossy(&buf[..n]))
    };
    // "\\?\Volume{id}\Users\…": the volume the file is on (none for a network share).
    let by_volume = final_path(VOLUME_NAME_GUID).ok_or("not on a local volume")?;
    let end = by_volume.strip_prefix(r"\\?\Volume{").and_then(|rest| rest.find('}')).ok_or("not on a local volume")? + r"\\?\Volume{".len();
    let (volume, id) = (format!("{}\\", &by_volume[..=end]), by_volume[r"\\?\Volume".len()..=end].to_string());
    // Its drive letter: the first "D:\" among the volume's mount points (a folder-mounted one has none).
    let mut names = vec![0u16; 1024];
    let mut length = 0u32;
    if unsafe { GetVolumePathNamesForVolumeNameW(wide(&volume).as_ptr(), names.as_mut_ptr(), names.len() as u32, &mut length) } == 0 {
        return Err("the volume's drive is unknown");
    }
    let names = String::from_utf16_lossy(&names[..(length as usize).min(names.len())]);
    let root = names
        .split('\0')
        .find(|r| r.len() == 3 && r.as_bytes()[0].is_ascii_alphabetic() && r.ends_with(":\\"))
        .ok_or("the volume has no drive letter")?
        .to_string();
    // The file by that drive ("\\?\D:\…"), so the bin moved to is the one checked here.
    let real = final_path(VOLUME_NAME_DOS).and_then(|p| p.strip_prefix(r"\\?\").map(str::to_string)).ok_or("the file's path is unknown")?;
    if !real.to_ascii_lowercase().starts_with(&root.to_ascii_lowercase()) {
        return Err("the file is on another drive than its volume says");
    }
    // Where Windows says it is must be where it was listed (no junction or `subst` between): the
    // listed path is moved, so its drive is the one checked below.
    if !typedup_core::folders::same_place(path, Path::new(&real)) {
        return Err("the file is not where it was listed");
    }
    let size = file.metadata().map_err(|_| "the file did not open")?.len();
    drop(file);

    let root_w = wide(&root);
    if unsafe { GetDriveTypeW(root_w.as_ptr()) } != DRIVE_FIXED {
        return Err("not a fixed drive");
    }
    let mut info = SHQUERYRBINFO { cbSize: std::mem::size_of::<SHQUERYRBINFO>() as u32, ..Default::default() };
    if unsafe { SHQueryRecycleBinW(root_w.as_ptr(), &mut info) } != 0 {
        return Err("no Recycle Bin on the drive");
    }
    let policy = r"Software\Microsoft\Windows\CurrentVersion\Policies\Explorer";
    if [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE].into_iter().any(|key| dword(key, policy, "NoRecycleFiles") == Some(1)) {
        return Err("the Recycle Bin is switched off by policy");
    }
    // The volume's own settings: Software\…\BitBucket\Volume\{id}.
    let key = format!(r"Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket\Volume\{id}");
    if dword(HKEY_CURRENT_USER, &key, "NukeOnDelete") == Some(1) {
        return Err("the Recycle Bin is switched off for the drive");
    }
    let max = dword(HKEY_CURRENT_USER, &key, "MaxCapacity").map(|mb| mb as u64 * 1024 * 1024).or_else(|| {
        // Not set: the 5% of the drive Windows gives by default.
        let mut total = 0u64;
        let ok = unsafe { GetDiskFreeSpaceExW(root_w.as_ptr(), std::ptr::null_mut(), &mut total, std::ptr::null_mut()) } != 0;
        ok.then_some(total / 20)
    });
    match max {
        Some(max) if size < max => Ok(Checked { path: path.to_path_buf() }),
        _ => Err("the file may not fit the Recycle Bin"),
    }
}

/// Into the Recycle Bin by the path it was listed and checked by; done only when it is gone from there.
fn recycle(file: &Checked) -> Result<(), &'static str> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::UI::Shell::{
        SHFileOperationW, FOF_ALLOWUNDO, FOF_NOCONFIRMATION, FOF_NOERRORUI, FOF_SILENT, FO_DELETE, SHFILEOPSTRUCTW,
    };
    // A list of paths, each ending in a zero, the list in another.
    let from: Vec<u16> = file.path.as_os_str().encode_wide().chain([0, 0]).collect();
    let mut operation: SHFILEOPSTRUCTW = unsafe { std::mem::zeroed() };
    operation.wFunc = FO_DELETE;
    operation.pFrom = from.as_ptr();
    operation.fFlags = (FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_NOERRORUI | FOF_SILENT) as u16;
    let result = unsafe { SHFileOperationW(&mut operation) };
    if result == 0 && operation.fAnyOperationsAborted == 0 && std::fs::symlink_metadata(&file.path).is_err() {
        Ok(())
    } else {
        Err("Windows did not move it")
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
