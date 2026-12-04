//! `typedup.exe --mcp` and `typedup.exe --meetings …`: the recordings for Claude, Cursor and a terminal
//! (`typedup_core::meetings` is all of it; here is only what Windows has to say). Not a copy of the
//! app: no window, no tray, no hand-over to a running copy, no network. Reads only.

use std::path::PathBuf;

use typedup_core::meetings::{self as core, Ask, Asked, When};

/// Does the job, if this process was started for it: its exit code. The first thing `main` asks,
/// before the transcription worker and anything of Tauri.
pub fn run_if_asked() -> Option<i32> {
    let args: Vec<String> = std::env::args_os().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
    let asked = core::asked(&args)?;
    // The server talks through pipes, as they are. Text for a person: a release build has no console
    // window of its own, so it takes the one of the terminal it was started from (a pipe or a file
    // given as its output stays the output).
    if !matches!(asked, Ok(Asked { ask: Ask::Mcp, .. })) {
        unsafe { windows_sys::Win32::System::Console::AttachConsole(windows_sys::Win32::System::Console::ATTACH_PARENT_PROCESS) };
    }
    let asked = match asked {
        Ok(asked) => asked,
        Err(usage) => {
            eprintln!("{usage}");
            return Some(64);
        }
    };
    // The app's version and system name, as Tauri has them: from its configuration.
    let conf: serde_json::Value = serde_json::from_str(include_str!("../tauri.conf.json")).unwrap_or_default();
    let folders = asked.data.map_or_else(|| folders(conf["identifier"].as_str().unwrap_or_default()), |folder| vec![folder]);
    Some(core::run(
        &asked.ask,
        conf["version"].as_str().unwrap_or("?"),
        &|| core::scan(&folders),
        &local,
        std::io::stdin().lock(),
        std::io::stdout(),
        std::io::stderr(),
    ))
}

/// Every folder recordings may be in (`recorder::folders`), found without Tauri: its
/// `app_local_data_dir` is %LOCALAPPDATA%\<system name>, its `app_config_dir` %APPDATA%\<system name>.
fn folders(identifier: &str) -> Vec<PathBuf> {
    let dir = |var: &str| std::env::var_os(var).map(|d| PathBuf::from(d).join(identifier));
    let saved = dir("APPDATA").and_then(|d| crate::settings::read_at(&d.join("settings.json")).ok()).unwrap_or_default();
    let default = dir("LOCALAPPDATA").map(|d| d.join("Recordings"));
    typedup_core::folders::distinct(default.into_iter().chain(saved.recordings_folder).chain(saved.past_folders))
}

/// Milliseconds since 1970 as this computer's local time, summer time as it was on that day.
fn local(ms: u64) -> When {
    use windows_sys::Win32::Foundation::SYSTEMTIME;
    let utc = core::utc(ms);
    let universal = SYSTEMTIME {
        wYear: utc.year as u16,
        wMonth: utc.month as u16,
        wDayOfWeek: 0,
        wDay: utc.day as u16,
        wHour: utc.hour as u16,
        wMinute: utc.minute as u16,
        wSecond: 0,
        wMilliseconds: 0,
    };
    let mut here: SYSTEMTIME = unsafe { std::mem::zeroed() };
    let done = unsafe { windows_sys::Win32::System::Time::SystemTimeToTzSpecificLocalTime(std::ptr::null(), &universal, &mut here) };
    if done == 0 {
        return utc;
    }
    When { year: here.wYear.into(), month: here.wMonth.into(), day: here.wDay.into(), hour: here.wHour.into(), minute: here.wMinute.into() }
}
