//! Updates, as on the Mac (`Sources/Recorder/Updater.swift`): a look at the signed list
//! (`windows/latest.json` on the site) every 30 minutes; the new version is downloaded and checked
//! against the update key, then installed when the person has been away from the computer a minute
//! and no window of the app is on the screen — or at once, from Settings. Windows' installer puts it
//! in place and starts the app again: in the tray after an install nobody saw, with its window after
//! "Restart to Update".

use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager};
use tauri_plugin_updater::{Error, Update, UpdaterExt};
use typedup_core::language::{fill, tr};

/// Set by the windows workflow: a copy built from source never updates itself (as on the Mac).
const RELEASE: bool = option_env!("TYPEDUP_RELEASE").is_some();
const FIRST_CHECK: Duration = Duration::from_secs(30);
const CHECK_EVERY: Duration = Duration::from_secs(30 * 60);
const RETRY_AFTER: Duration = Duration::from_secs(30 * 60);
const IDLE_NEEDED: Duration = Duration::from_secs(60);

#[derive(Clone)]
enum Status {
    Idle,
    Checking,
    Downloading(String),
    Ready(String, Option<String>),
    Installing(String),
    Failed(Why),
}

#[derive(Clone, Copy)]
enum Why {
    NoConnection,
    NotOurs,
    NotInstalled,
}

struct State {
    status: Status,
    automatic: bool,
    started: Instant,
    last_try: Option<Instant>,
    last_checked: Option<SystemTime>,
    ready: Option<(Update, Vec<u8>)>,
}

pub struct Updates(Mutex<State>);

/// The updates line of Settings, worded as on the Mac (`SettingsView.line`).
#[derive(Serialize)]
pub struct Line {
    pub title: String,
    pub detail: String,
    /// When the last check went through (ms since 1970): Settings shows it in the person's own format.
    checked: Option<u64>,
    /// "check" or "restart", with its label.
    action: Option<&'static str>,
    button: Option<&'static str>,
    working: bool,
}

impl Updates {
    pub fn new(automatic: bool) -> Self {
        Updates(Mutex::new(State {
            status: Status::Idle,
            automatic,
            started: Instant::now(),
            last_try: None,
            last_checked: None,
            ready: None,
        }))
    }

    pub fn automatic(&self) -> bool {
        self.0.lock().unwrap().automatic
    }

    pub fn set_automatic(&self, on: bool) {
        self.0.lock().unwrap().automatic = on;
    }

    /// `waits`: what "Restart to Update" waits for, worded (`waits_for`; the Mac's `canRestartWhenAsked`).
    pub fn line(&self, waits: Option<&'static str>) -> Line {
        let s = self.0.lock().unwrap();
        let failed = |what: &'static str| if s.automatic { format!("{what} {}", tr("Typed Up tries again by itself.")) } else { what.into() };
        let line = |title: String, detail: String, action: Option<&'static str>, button: Option<&'static str>| Line {
            title,
            detail,
            checked: None,
            action,
            button,
            working: false,
        };
        let working = |title: String| Line { working: true, ..line(title, String::new(), None, None) };
        if !RELEASE {
            return line(tr("Updates are off").into(), tr("This copy was built from source.").into(), None, None);
        }
        match &s.status {
            Status::Idle => match s.last_checked {
                None => line(tr("Not checked yet").into(), String::new(), Some("check"), Some(tr("Check Now"))),
                Some(when) => Line {
                    checked: when.duration_since(UNIX_EPOCH).ok().map(|d| d.as_millis() as u64),
                    ..line(tr("Typed Up is up to date").into(), String::new(), Some("check"), Some(tr("Check Now")))
                },
            },
            Status::Checking => working(tr("Checking for updates…").into()),
            Status::Downloading(version) => working(fill("Downloading version {}…", &[version])),
            Status::Ready(version, notes) => {
                let when = if let Some(waits) = waits {
                    waits
                } else if s.automatic {
                    tr("It installs itself when you are away from the computer, or now if you restart.")
                } else {
                    tr("It is installed when you restart Typed Up from here.")
                };
                let detail = notes.iter().map(String::as_str).chain([when]).collect::<Vec<_>>().join(" ");
                let (action, button) = if waits.is_none() { (Some("restart"), Some(tr("Restart to Update"))) } else { (None, None) };
                line(fill("Version {} is ready", &[version]), detail, action, button)
            }
            Status::Installing(version) => working(fill("Installing version {}…", &[version])),
            Status::Failed(Why::NoConnection) => line(
                tr("Couldn’t check for updates").into(),
                failed(tr("The site didn’t answer.")),
                Some("check"),
                Some(tr("Try Again")),
            ),
            Status::Failed(Why::NotOurs) => line(
                tr("The update didn’t pass its checks").into(),
                failed(tr("Nothing was installed.")),
                Some("check"),
                Some(tr("Try Again")),
            ),
            Status::Failed(Why::NotInstalled) => line(
                tr("The update couldn’t be installed").into(),
                failed(tr("The version you have keeps working.")),
                Some("check"),
                Some(tr("Try Again")),
            ),
        }
    }
}

/// Starts the clock that checks and installs by itself.
pub fn start(app: &AppHandle) {
    if !RELEASE {
        log::info!("[update] off: built from source");
        return;
    }
    let app = app.clone();
    std::thread::spawn(move || loop {
        std::thread::sleep(Duration::from_secs(15));
        let (check, install) = {
            let s = app.state::<Updates>();
            let s = s.0.lock().unwrap();
            let due = match s.last_try {
                None => s.started.elapsed() >= FIRST_CHECK,
                Some(at) => at.elapsed() >= if matches!(s.status, Status::Failed(_)) { RETRY_AFTER } else { CHECK_EVERY },
            };
            let idle = matches!(s.status, Status::Idle | Status::Failed(_));
            let ready = matches!(s.status, Status::Ready(..));
            (s.automatic && idle && due, s.automatic && ready && away() >= IDLE_NEEDED)
        };
        // Nor under a transcription or the model's download: they would stop (asked for, it may — as on the Mac).
        if install && !on_screen(&app) && !crate::detect::in_call(&app) && !crate::transcription::busy(&app) {
            install_now(&app, true);
        } else if check {
            check_now(&app);
        }
    });
}

/// Looks now, and downloads what it finds. Nothing happens while a check or an install is on.
pub fn check_now(app: &AppHandle) {
    if !RELEASE {
        return;
    }
    {
        let s = app.state::<Updates>();
        let mut s = s.0.lock().unwrap();
        if matches!(s.status, Status::Checking | Status::Downloading(_) | Status::Installing(_)) {
            return;
        }
        s.status = Status::Checking;
        s.last_try = Some(Instant::now());
        s.ready = None;
    }
    changed(app);
    log::debug!("[update] checking");
    let found = tauri::async_runtime::block_on(async { app.updater()?.check().await });
    let update = match found {
        Ok(Some(update)) => update,
        Ok(None) => {
            log::debug!("[update] up to date");
            return set(app, Status::Idle, true);
        }
        Err(error) => return fail(app, error, Why::NoConnection),
    };
    log::info!("[update] version {} is out, downloading", update.version);
    set(app, Status::Downloading(update.version.clone()), true);
    match tauri::async_runtime::block_on(update.download(|_, _| {}, || {})) {
        Ok(bytes) => {
            log::info!("[update] version {} downloaded ({:.1} MB), installs when the computer is idle", update.version, bytes.len() as f64 / 1e6);
            let notes = update.body.clone().filter(|n| !n.trim().is_empty());
            {
                // Together: the clock installs on seeing Ready, and must find the bytes with it.
                let s = app.state::<Updates>();
                let mut s = s.0.lock().unwrap();
                s.status = Status::Ready(update.version.clone(), notes);
                s.ready = Some((update, bytes));
            }
            changed(app);
        }
        Err(error) => {
            let why = match error {
                Error::Minisign(_)
                | Error::Base64(_)
                | Error::SignatureUtf8(_)
                | Error::SignedVersionMismatch { .. }
                | Error::MissingSignedVersion => Why::NotOurs,
                _ => Why::NoConnection,
            };
            fail(app, error, why);
        }
    }
}

/// What an update waits for: a call or a recording, a transcription, the model's download — it
/// would stop them (Mac invariant 19). None: it can go now.
pub fn waits_for(app: &AppHandle) -> Option<&'static str> {
    if crate::detect::in_call(app) {
        return Some(tr("It can be installed after the call."));
    }
    if crate::import::busy() {
        return Some(tr("It can be installed once the file is imported."));
    }
    crate::transcription::update_waits(app)
}

/// Installs the downloaded version: the app quits here, Windows' installer starts it again —
/// in the tray when nobody asked for it (`unnoticed`), with its window when someone did, as on the Mac.
pub fn install_now(app: &AppHandle, unnoticed: bool) {
    if let Some(waits) = waits_for(app) {
        log::info!("[update] not now: {waits}");
        return; // never during a call, a recording or a transcription
    }
    let ready = {
        let s = app.state::<Updates>();
        let mut s = s.0.lock().unwrap();
        let ready = s.ready.take();
        if let Some((update, _)) = &ready {
            s.status = Status::Installing(update.version.clone());
        }
        ready
    };
    let Some((update, bytes)) = ready else { return };
    changed(app);
    let marker = restart_marker(app);
    if let Some(marker) = &marker {
        let _ = marker.parent().map(std::fs::create_dir_all);
        if let Err(error) = std::fs::write(marker, if unnoticed { "tray" } else { "window" }) {
            log::warn!("[update] restart marker: {error}"); // the next start then goes by its arguments
        }
    }
    log::info!("[update] installing {}{}", update.version, if unnoticed { " unnoticed" } else { "" });
    // The installer ends this process without the app's Exit: its last line is said here.
    crate::ended(app, &format!("installing version {}", update.version));
    if let Err(error) = update.install(bytes) {
        crate::mark_running(app); // still running after all
        if let Some(marker) = marker {
            let _ = std::fs::remove_file(marker);
        }
        fail(app, error, Why::NotInstalled);
    }
}

// The installer starts the app with the arguments the old copy had (--background from sign-in, or
// none), and the updater plugin does not let the app change them: so the old copy leaves word.
// shortcut: an installer that fails after the app has quit leaves the word for the next start, which
// then shows itself that way once; a flag in the installer's /ARGS would be exact.
fn restart_marker(app: &AppHandle) -> Option<PathBuf> {
    app.path().app_config_dir().ok().map(|dir| dir.join("restart-after-update"))
}

/// This start is the one after an update: `Some(true)` — show the window ("Restart to Update"),
/// `Some(false)` — stay in the tray (nobody saw it). The word is used up by reading it.
pub fn restarted_after_update(app: &AppHandle) -> Option<bool> {
    let marker = restart_marker(app)?;
    let word = std::fs::read_to_string(&marker).ok()?;
    let _ = std::fs::remove_file(&marker);
    Some(word == "window")
}

/// A window of the app in front of the person: an update does not restart it under them.
fn on_screen(app: &AppHandle) -> bool {
    app.webview_windows()
        .values()
        .any(|w| w.is_visible().unwrap_or(false) && !w.is_minimized().unwrap_or(false))
}

fn set(app: &AppHandle, status: Status, checked: bool) {
    {
        let s = app.state::<Updates>();
        let mut s = s.0.lock().unwrap();
        s.status = status;
        if checked {
            s.last_checked = Some(SystemTime::now());
        }
    }
    changed(app);
}

fn fail(app: &AppHandle, error: Error, why: Why) {
    log::warn!("[update] {error}");
    set(app, Status::Failed(why), false);
}

/// Settings redraws its updates line.
fn changed(app: &AppHandle) {
    let _ = app.emit("settings-changed", ());
}

/// How long since the last key press or mouse move, in this session.
fn away() -> Duration {
    use windows_sys::Win32::System::SystemInformation::GetTickCount;
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetLastInputInfo, LASTINPUTINFO};
    let mut info = LASTINPUTINFO { cbSize: std::mem::size_of::<LASTINPUTINFO>() as u32, dwTime: 0 };
    if unsafe { GetLastInputInfo(&mut info) } == 0 {
        return Duration::ZERO;
    }
    Duration::from_millis(unsafe { GetTickCount() }.wrapping_sub(info.dwTime) as u64)
}
