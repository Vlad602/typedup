//! Settings → Help → "Diagnostics" (= the Mac's `Diagnostics`): one .txt to send when something goes
//! wrong on someone's computer, the only way to look at a problem we cannot see. A summary of what is
//! set up, then the app's log files, oldest first. The transcription process writes into the same log
//! (`worker.rs`), a panic too (`main.rs`), and so do the windows' script errors (`ui/errors.js`).
//!
//! Nothing the person owns goes in (the Mac's rule): no audio, no transcript text, no names of
//! recordings but the app's own dated ones (`shown_name`), no folder paths (taken out of the log too).

use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;

use tauri::{AppHandle, Manager};
use tauri_plugin_autostart::ManagerExt;
use typedup_core::diagnostics::{log_order, redact, section};
use typedup_core::language::tr;
use windows::Win32::Media::Audio::{eCapture, eRender};

use crate::transcription::{self, Model};
use crate::{audio, detect, recorder, settings, updates};

/// The log's file name in the app's log folder (`%LOCALAPPDATA%\app.typedup.windows\logs`).
pub const LOG_NAME: &str = "typedup";

/// "Save…": Windows' own save dialog, then the file. Its name when saved, none when cancelled.
#[tauri::command]
pub async fn save_diagnostics(app: AppHandle) -> Result<Option<String>, String> {
    let owner = app.get_webview_window("settings").and_then(|w| w.hwnd().ok()).map(|h| h.0 as isize);
    let name = format!("Typed Up diagnostics {}.txt", local_time(false));
    let picked = std::thread::spawn(move || pick_file(owner, tr("Save Diagnostics"), &name, "txt", &[])).join().map_err(|_| "the save dialog failed")?;
    let Some(path) = picked else { return Ok(None) };
    let gathered = app.clone();
    // A thread of its own: the audio devices are listed through COM.
    let text = std::thread::spawn(move || text(&gathered)).join().map_err(|_| "the diagnostics could not be gathered")?;
    std::fs::write(&path, text).map_err(|e| {
        log::error!("[diagnostics] not saved: {e}");
        e.to_string()
    })?;
    log::info!("[diagnostics] saved");
    Ok(path.file_name().map(|n| n.to_string_lossy().into_owned()))
}

/// "Open Log Folder".
#[tauri::command]
pub fn open_log_folder(app: AppHandle) -> Result<(), String> {
    crate::recordings::open(&app.path().app_log_dir().map_err(|e| e.to_string())?)
}

fn text(app: &AppHandle) -> String {
    use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};
    let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let yes = |on: bool| if on { "on" } else { "off" }.to_string();
    let mut out = format!(
        "Typed Up diagnostics, saved {}\nNo audio, no transcripts, no names of recordings, folders or people: states and counts only.\n",
        local_time(true)
    );

    section(&mut out, "App", &[
        ("Version", app.package_info().version.to_string()),
        ("Language", typedup_core::language::current().to_string()),
        ("Log level", format!("{} for Typed Up, Info for the libraries", crate::OWN_LOG_LEVEL)),
    ]);

    let cores = std::thread::available_parallelism().map_or(0, |n| n.get());
    section(&mut out, "Computer", &[
        ("Windows", windows_version()),
        ("Processor", format!("{} ({cores} threads)", processor())),
        ("Architecture", format!("{}, AVX2 {}", std::env::consts::ARCH, avx2())),
        ("Memory", memory()),
    ]);

    section(&mut out, "Audio", &[
        ("Default input", audio::default_device_name(eCapture)),
        ("Default output", audio::default_device_name(eRender)),
        ("Inputs", audio::device_names(eCapture).join(" | ")),
        ("Outputs", audio::device_names(eRender).join(" | ")),
    ]);

    let saved = settings::load(app);
    let folder = recorder::folder(app).ok();
    let count = |ext: &str| {
        folder.as_ref().and_then(|f| std::fs::read_dir(f).ok()).map_or(0, |entries| {
            entries.flatten().filter(|e| e.path().extension().is_some_and(|x| x == ext)).count()
        })
    };
    let where_ = match &saved.recordings_folder {
        None => "the default".to_string(),
        Some(own) if own.is_dir() => "one of the person's own".to_string(),
        Some(_) => "one of the person's own, not there now (the default is used)".to_string(),
    };
    section(&mut out, "Settings", &[
        ("Open at login", yes(app.autolaunch().is_enabled().unwrap_or(false))),
        ("Auto-capture", yes(saved.auto_capture)),
        ("Update automatically", yes(saved.update_automatically)),
        ("Transcribe on the graphics chip", yes(saved.built_in_graphics)),
        ("Recordings folder", where_),
        ("Recordings", format!("{} (.m4a), {} transcripts (.txt)", count("m4a"), count("txt"))),
    ]);

    let (model, running, failed) = transcription::with_state(app, |s| (s.model, s.running.is_some(), s.failed.len()));
    let model = match model {
        Model::Checking => "checking".to_string(),
        Model::Downloading(percent) => format!("downloading, {percent}%"),
        Model::Missing => "not downloaded (tried again in a while)".to_string(),
        Model::Ready => "ready".to_string(),
    };
    let line = app.state::<updates::Updates>().line(None);
    section(&mut out, "Now", &[
        ("In a call", yes(detect::in_call(app))),
        ("Speech model", model),
        ("Transcribing", yes(running)),
        ("Transcripts failed in this run", failed.to_string()),
        ("Updates", [line.title, line.detail].join(". ").trim_end_matches(". ").to_string()),
    ]);

    out.push_str("\n\nLog, oldest first\n");
    log::logger().flush();
    if let Ok(dir) = app.path().app_log_dir() {
        let names: Vec<String> = std::fs::read_dir(&dir)
            .map(|entries| entries.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect())
            .unwrap_or_default();
        for name in log_order(LOG_NAME, &names) {
            let bytes = std::fs::read(dir.join(&name)).unwrap_or_default();
            out.push_str(&format!("\n----- {name} -----\n{}", String::from_utf8_lossy(&bytes)));
        }
    }

    let mut paths = Vec::new();
    if let Some(folder) = folder {
        paths.push((folder.display().to_string(), "<recordings folder>"));
    }
    if let Some(own) = saved.recordings_folder {
        paths.push((own.display().to_string(), "<recordings folder>"));
    }
    if let Ok(profile) = std::env::var("USERPROFILE") {
        paths.push((profile, "%USERPROFILE%"));
    }
    redact(&out, &paths)
}

/// "Windows 11 24H2, build 26100.2314": the registry has it (GetVersionEx says what the manifest asks).
pub fn windows_version() -> String {
    const KEY: &str = r"SOFTWARE\Microsoft\Windows NT\CurrentVersion";
    let build: u32 = registry_text(KEY, "CurrentBuild").and_then(|b| b.parse().ok()).unwrap_or(0);
    format!(
        "Windows {} {}, build {build}.{}",
        if build >= 22_000 { 11 } else { 10 },
        registry_text(KEY, "DisplayVersion").unwrap_or_default(),
        registry_number(KEY, "UBR").unwrap_or(0)
    )
}

pub(crate) fn processor() -> String {
    registry_text(r"HARDWARE\DESCRIPTION\System\CentralProcessor\0", "ProcessorNameString")
        .map_or_else(|| "unknown".into(), |name| name.trim().to_string())
}

/// whisper.cpp runs several times faster with it.
fn avx2() -> &'static str {
    #[cfg(target_arch = "x86_64")]
    return if std::arch::is_x86_feature_detected!("avx2") { "yes" } else { "no" };
    #[cfg(not(target_arch = "x86_64"))]
    return "does not apply";
}

/// What the processor can do that whisper.cpp's speed hangs on (the transcription's log).
pub(crate) fn cpu_features() -> String {
    #[cfg(target_arch = "x86_64")]
    return format!(
        "AVX2 {}, FMA {}, AVX-512 {}",
        avx2(),
        if std::arch::is_x86_feature_detected!("fma") { "yes" } else { "no" },
        if std::arch::is_x86_feature_detected!("avx512f") { "yes" } else { "no" }
    );
    #[cfg(not(target_arch = "x86_64"))]
    return format!("{}, no AVX", std::env::consts::ARCH);
}

const GB: f64 = 1_073_741_824.0;

/// "16.0 GB total, 2.1 GB available": little available, and Whisper waits on the disk.
pub(crate) fn memory() -> String {
    use windows_sys::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    let mut status: MEMORYSTATUSEX = unsafe { std::mem::zeroed() };
    status.dwLength = std::mem::size_of::<MEMORYSTATUSEX>() as u32;
    if unsafe { GlobalMemoryStatusEx(&mut status) } == 0 {
        return "unknown".into();
    }
    format!("{:.1} GB total, {:.1} GB available", status.ullTotalPhys as f64 / GB, status.ullAvailPhys as f64 / GB)
}

/// This process so far: "peak 1.4 GB, 812k page faults" (the transcription's log).
pub(crate) fn own_memory() -> String {
    use windows_sys::Win32::System::ProcessStatus::{GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS};
    let mut counters: PROCESS_MEMORY_COUNTERS = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
    let process = unsafe { windows::Win32::System::Threading::GetCurrentProcess() };
    if unsafe { GetProcessMemoryInfo(process.0, &mut counters, size) } == 0 {
        return "unknown".into();
    }
    format!("peak {:.1} GB, {}k page faults", counters.PeakWorkingSetSize as f64 / GB, counters.PageFaultCount / 1000)
}

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain([0]).collect()
}

fn registry_text(key: &str, name: &str) -> Option<String> {
    use windows_sys::Win32::System::Registry::{RegGetValueW, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ};
    let mut buffer = [0u16; 256];
    let mut size = std::mem::size_of_val(&buffer) as u32;
    let (key, name) = (wide(key), wide(name));
    let found = unsafe {
        RegGetValueW(HKEY_LOCAL_MACHINE, key.as_ptr(), name.as_ptr(), RRF_RT_REG_SZ, std::ptr::null_mut(), buffer.as_mut_ptr().cast(), &mut size)
    };
    // The size counts the closing zero.
    (found == 0).then(|| String::from_utf16_lossy(&buffer[..(size as usize / 2).saturating_sub(1)]))
}

fn registry_number(key: &str, name: &str) -> Option<u32> {
    use windows_sys::Win32::System::Registry::{RegGetValueW, HKEY_LOCAL_MACHINE, RRF_RT_REG_DWORD};
    let (mut value, mut size) = (0u32, 4u32);
    let (key, name) = (wide(key), wide(name));
    let found = unsafe {
        RegGetValueW(HKEY_LOCAL_MACHINE, key.as_ptr(), name.as_ptr(), RRF_RT_REG_DWORD, std::ptr::null_mut(), (&mut value as *mut u32).cast(), &mut size)
    };
    (found == 0).then_some(value)
}

/// "2026-11-30" for the file's name, "2026-11-30 14:03" in it.
fn local_time(with_clock: bool) -> String {
    let t = unsafe { windows::Win32::System::SystemInformation::GetLocalTime() };
    let date = format!("{:04}-{:02}-{:02}", t.wYear, t.wMonth, t.wDay);
    if with_clock { format!("{date} {:02}:{:02}", t.wHour, t.wMinute) } else { date }
}

/// Windows' own save dialog on the Desktop with the name filled in; none when cancelled. `types`: its
/// "Save as type" list, a name and a file extension each ("Export…", `recordings.rs`); the extension
/// in the name follows the type picked.
pub fn pick_file(owner: Option<isize>, title: &str, name: &str, extension: &str, types: &[(&str, &str)]) -> Option<PathBuf> {
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::HWND;
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoTaskMemFree, IBindCtx, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED,
        COINIT_DISABLE_OLE1DDE,
    };
    use windows::Win32::UI::Shell::{
        FOLDERID_Desktop, FileSaveDialog, IFileSaveDialog, IShellItem, SHCreateItemFromParsingName, SHGetKnownFolderPath,
        FOS_FORCEFILESYSTEM, KF_FLAG_DEFAULT, SIGDN_FILESYSPATH,
    };
    use windows::Win32::UI::Shell::Common::COMDLG_FILTERSPEC;
    // The list's texts live until the dialog is closed.
    let texts: Vec<(Vec<u16>, Vec<u16>)> = types.iter().map(|(name, extension)| (wide(name), wide(&format!("*.{extension}")))).collect();
    let list: Vec<COMDLG_FILTERSPEC> =
        texts.iter().map(|(name, spec)| COMDLG_FILTERSPEC { pszName: PCWSTR(name.as_ptr()), pszSpec: PCWSTR(spec.as_ptr()) }).collect();
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE).ok().ok()?;
        let dialog: IFileSaveDialog = CoCreateInstance(&FileSaveDialog, None, CLSCTX_INPROC_SERVER).ok()?;
        dialog.SetOptions(dialog.GetOptions().ok()? | FOS_FORCEFILESYSTEM).ok()?;
        let _ = dialog.SetTitle(PCWSTR(wide(title).as_ptr()));
        if !list.is_empty() {
            let _ = dialog.SetFileTypes(&list);
        }
        let _ = dialog.SetDefaultExtension(PCWSTR(wide(extension).as_ptr()));
        let _ = dialog.SetFileName(PCWSTR(wide(name).as_ptr()));
        if let Ok(desktop) = SHGetKnownFolderPath(&FOLDERID_Desktop, KF_FLAG_DEFAULT, None) {
            if let Ok(item) = SHCreateItemFromParsingName::<_, _, IShellItem>(PCWSTR(desktop.0), None::<&IBindCtx>) {
                let _ = dialog.SetFolder(&item);
            }
            CoTaskMemFree(Some(desktop.0 as *const _));
        }
        dialog.Show(owner.map(|h| HWND(h as *mut _))).ok()?; // an error is "Cancel"
        let text = dialog.GetResult().ok()?.GetDisplayName(SIGDN_FILESYSPATH).ok()?;
        let path = PathBuf::from(std::ffi::OsString::from_wide(text.as_wide()));
        CoTaskMemFree(Some(text.0 as *const _));
        Some(path)
    }
}

