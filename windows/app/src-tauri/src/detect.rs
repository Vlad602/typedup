//! Call detection (= `Sources/Recorder/MeetingMonitor.swift`): every 1.5 s, which processes hold an
//! active audio session — output to speakers or headphones, input from a microphone — on any active
//! device, as Windows' session manager sees them. Their executable names up the parent chain give the
//! source (`typedup_core::sources`), and the debouncer (`typedup_core::debounce`) says when a call
//! starts, goes quiet, comes back and ends.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime};

use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager};
use crate::recorder::{self, Command};
use crate::settings;
use typedup_core::debounce::{CallDebouncer, Event, Source};
use typedup_core::language::{fill, tr};
use typedup_core::sources::{active_sources, AudioUse, Kind, ALL};
use typedup_core::stopped::{clock, StoppedCall, AT_LAUNCH, BEAT};
use windows::core::Interface;
use windows::Win32::Foundation::CloseHandle;
use windows::Win32::Media::Audio::{
    eCapture, eRender, AudioSessionStateActive, IAudioSessionControl2, IAudioSessionManager2, IMMDevice,
    IMMDeviceEnumerator, MMDeviceEnumerator, DEVICE_STATE_ACTIVE,
};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_ALL, COINIT_MULTITHREADED};
use windows::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS,
};

const POLL: Duration = Duration::from_millis(1500);

/// What the main window's status card shows: the line, whether a call is on, whether it is recorded.
#[derive(Clone, Serialize)]
pub struct Shown {
    text: String,
    live: bool,
    recording: bool,
    auto_capture: bool,
}

/// The call as the app sees it (= the Mac's `AppState`: meeting active, recording, stopped by hand).
#[derive(Default)]
struct Call {
    source: Option<String>,
    quiet: bool,
    recording: bool,
    /// Stopped by hand: not started again until this call ends (`userStoppedCurrentCall`); through a
    /// restart of the app too (`keep_stopped`, `typedup_core::stopped`).
    stopped: bool,
    /// The recording could not start (the recorder said so).
    failed: bool,
}

#[derive(Default)]
pub struct Status(Mutex<Call>);

impl Call {
    fn shown(&self, auto_capture: bool) -> Shown {
        let who = name(self.source.as_deref());
        let text = match self {
            Call { source: None, .. } => tr("Waiting for a call").into(),
            Call { recording: true, quiet: true, .. } => fill("{} went quiet", &[&who]),
            Call { recording: true, .. } => fill("Recording · {}", &[&who]),
            Call { failed: true, .. } => fill("In a call · {} · not recorded", &[&who]),
            Call { stopped: true, .. } => fill("In a call · {} · recording stopped", &[&who]),
            _ if !auto_capture => fill("In a call · {} · auto-capture off", &[&who]),
            _ => fill("In a call · {}", &[&who]),
        };
        Shown { text, live: self.source.is_some(), recording: self.recording, auto_capture }
    }
}

impl Call {
    /// A detector event: what the recorder is told.
    fn on(&mut self, event: &Event, auto_capture: bool) -> Vec<Command> {
        match event {
            Event::Started { source_id } => {
                *self = Call { source: Some(source_id.clone()), recording: auto_capture, ..Call::default() };
                if auto_capture { vec![Command::Start(source_id.clone())] } else { vec![] }
            }
            Event::Quiet => {
                self.quiet = true;
                if self.recording { vec![Command::Quiet] } else { vec![] }
            }
            Event::Resumed => {
                self.quiet = false;
                if self.recording { vec![Command::Resume] } else { vec![] }
            }
            Event::Ended => {
                *self = Call::default();
                vec![Command::End] // nothing to end is no harm
            }
        }
    }

    /// "Stop": the file is finished; this call is not recorded again by itself.
    fn stop(&mut self) -> Vec<Command> {
        if !self.recording {
            return vec![];
        }
        (self.recording, self.stopped) = (false, true);
        vec![Command::End]
    }

    /// "Record", in a call not being recorded: a new file.
    fn record(&mut self) -> Vec<Command> {
        let Some(source) = self.source.clone().filter(|_| !self.recording) else { return vec![] };
        (self.recording, self.stopped, self.failed) = (true, false, false);
        // Started while quiet: the recorder holds the sound until the call comes back, as it would.
        if self.quiet { vec![Command::Start(source), Command::Quiet] } else { vec![Command::Start(source)] }
    }
}

/// The status now, for a window that opens mid-call; later changes come as `call-changed`.
#[tauri::command]
pub fn call_status(app: AppHandle) -> Shown {
    app.state::<Status>().0.lock().unwrap().shown(settings::load(&app).auto_capture)
}

/// "Stop" on the status card.
#[tauri::command]
pub fn stop_recording(app: AppHandle) {
    log::info!("[detect] stop, by the user");
    update(&app, Call::stop);
}

/// "Record" on the status card.
#[tauri::command]
pub fn start_recording(app: AppHandle) {
    log::info!("[detect] record, by the user");
    update(&app, Call::record);
}

/// The recorder could not record this call.
pub fn not_recorded(app: &AppHandle) {
    update(app, |call| {
        (call.recording, call.failed) = (false, call.source.is_some());
        vec![]
    });
}

/// Changes the call, sends the recorder what follows, and shows the result.
fn update(app: &AppHandle, f: impl FnOnce(&mut Call) -> Vec<Command>) {
    let auto_capture = settings::load(app).auto_capture;
    let (commands, shown) = {
        let status = app.state::<Status>();
        let mut call = status.0.lock().unwrap();
        let commands = f(&mut call);
        (commands, call.shown(auto_capture))
    };
    for command in commands {
        recorder::send(app, command);
    }
    if let Some(tray) = app.tray_by_id("main") {
        let _ = tray.set_tooltip(Some(format!("Typed Up: {}", shown.text)));
    }
    let _ = app.emit("call-changed", shown);
    let _ = app.emit("settings-changed", ()); // its updates line says "after the call"
}

/// After the auto-capture switch moved: the line says so.
pub fn refresh(app: &AppHandle) {
    update(app, |_| vec![]);
}

/// Starts the detector on its own thread. Its events go to the log and, as `call-changed`, to the windows.
pub fn start(app: &AppHandle) {
    let app = app.clone();
    std::thread::spawn(move || {
        let enumerator: windows::core::Result<IMMDeviceEnumerator> = unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED)
                .ok()
                .and_then(|_| CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL))
        };
        let enumerator = match enumerator {
            Ok(enumerator) => enumerator,
            Err(error) => return log::error!("[detect] off: {error}"),
        };
        let started = Instant::now();
        let launched = unix_now();
        // The call stopped by hand before this run, looked at once: when this run finds its first call.
        let mut remembered = stopped_file(&app).and_then(|p| std::fs::read_to_string(p).ok()).and_then(|t| StoppedCall::from_text(&t));
        let (mut kept, mut on_disk) = (None, true); // a file from before goes once its one look is done
        let mut debouncer = CallDebouncer::default();
        let mut failing = false;
        loop {
            let uses = match audio_uses(&enumerator) {
                Ok(uses) => {
                    failing = false;
                    uses
                }
                Err(error) => {
                    // A poll that could not look is skipped, not taken for silence: the call is not
                    // made "quiet" by a device list changing under it (headphones plugged in).
                    if !failing {
                        log::warn!("[detect] audio sessions: {error}");
                    }
                    failing = true;
                    std::thread::sleep(POLL);
                    continue;
                }
            };
            let active: Vec<Source> = active_sources(&uses, |_| true)
                .into_iter()
                .map(|s| Source { id: s.id.to_string(), is_browser: s.kind == Kind::Browser })
                .collect();
            // An ended call is named by the source it had before this poll (none now, or the next one's).
            let before = debouncer.source_id().map(str::to_owned);
            for event in debouncer.poll(started.elapsed().as_secs_f64(), &active) {
                let id = if event == Event::Ended { before.as_deref() } else { debouncer.source_id() };
                let still = match &event {
                    Event::Started { source_id } => remembered.take().filter(|r| r.is_still(source_id, launched, unix_now())),
                    _ => None,
                };
                changed(&app, &event, name(id), still.as_ref());
                if let Some(call) = still {
                    kept = Some((call, None)); // written again now, with this run's "seen"
                }
            }
            // No call found at the start: the remembered one is over. Until then its file stays, so a
            // crash in those seconds does not lose it.
            if remembered.is_some() && started.elapsed() > Duration::from_secs(AT_LAUNCH) {
                remembered = None;
            }
            if remembered.is_none() {
                keep_stopped(&app, &mut kept, &mut on_disk);
            }
            std::thread::sleep(POLL);
        }
    });
}

/// The source's name, as the status shows it ("Zoom").
pub fn name(id: Option<&str>) -> &'static str {
    ALL.iter().find(|s| Some(s.id) == id).map(|s| s.name).unwrap_or("a call")
}

fn changed(app: &AppHandle, event: &Event, who: &str, stopped_before: Option<&StoppedCall>) {
    log::info!("[detect] {event:?} ({who})");
    if let Some(stopped) = stopped_before {
        let offset = tauri_plugin_log::TimezoneStrategy::UseLocal.get_now().offset().whole_seconds() as i64;
        log::info!("[detect] call in {who} stopped by hand at {}, not recorded after restart", clock(stopped.stopped, offset));
        return update(app, |call| {
            call.on(event, false);
            call.stopped = true;
            vec![]
        });
    }
    let auto_capture = settings::load(app).auto_capture;
    if !auto_capture && matches!(event, Event::Started { .. }) {
        log::info!("[detect] auto-capture is off — not recording");
    }
    update(app, |call| call.on(event, auto_capture));
}

/// %APPDATA%\app.typedup.windows\stopped-call.txt: the call stopped by hand, for the next run.
fn stopped_file(app: &AppHandle) -> Option<PathBuf> {
    app.path().app_config_dir().ok().map(|dir| dir.join("stopped-call.txt"))
}

fn unix_now() -> u64 {
    SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// After each poll: while a call stopped by hand goes on, it is written down, again every `BEAT` s with
/// when it was seen; with none, the file goes (once). `kept`: the call and when it was last written.
fn keep_stopped(app: &AppHandle, kept: &mut Option<(StoppedCall, Option<Instant>)>, on_disk: &mut bool) {
    let status = app.state::<Status>();
    let source = {
        let call = status.0.lock().unwrap();
        call.source.clone().filter(|_| call.stopped)
    };
    let Some(path) = stopped_file(app) else { return };
    let Some(source) = source else {
        *kept = None;
        if std::mem::take(on_disk) {
            let _ = std::fs::remove_file(&path);
        }
        return;
    };
    let now = unix_now();
    match kept {
        Some((call, written)) if call.source == source => {
            if written.is_some_and(|at| at.elapsed() < Duration::from_secs(BEAT)) {
                return;
            }
            (call.seen, *written) = (now, Some(Instant::now()));
        }
        _ => *kept = Some((StoppedCall { source, stopped: now, seen: now }, Some(Instant::now()))),
    }
    let text = kept.as_ref().map(|(call, _)| call.to_text()).unwrap_or_default();
    let written = path.parent().map_or(Ok(()), std::fs::create_dir_all).and_then(|_| std::fs::write(&path, text));
    match written {
        Ok(()) => *on_disk = true,
        Err(error) => log::warn!("[detect] the stopped call is not kept for a restart: {error}"),
    }
}

/// A call is on (and so, as a rule, a recording): no update is put in then (the Mac's rule).
pub fn in_call(app: &AppHandle) -> bool {
    app.state::<Status>().0.lock().unwrap().source.is_some()
}

/// Every process with an active audio session now, with its chain of executable names. Not this app.
fn audio_uses(enumerator: &IMMDeviceEnumerator) -> windows::core::Result<Vec<AudioUse>> {
    let mut by_pid: HashMap<u32, (bool, bool)> = HashMap::new();
    let own = std::process::id();
    for (flow, input) in [(eRender, false), (eCapture, true)] {
        let devices = unsafe { enumerator.EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE)? };
        for i in 0..unsafe { devices.GetCount()? } {
            // A device that will not answer (a virtual one, one being unplugged) must not hide the others.
            let Ok(pids) = (unsafe { devices.Item(i) }).and_then(|device| unsafe { active_pids(&device) }) else {
                continue;
            };
            for pid in pids.into_iter().filter(|&pid| pid != 0 && pid != own) {
                let entry = by_pid.entry(pid).or_default(); // pid 0: the system sounds
                if input { entry.0 = true } else { entry.1 = true }
            }
        }
    }
    if by_pid.is_empty() {
        return Ok(Vec::new());
    }
    let processes = processes()?;
    Ok(by_pid
        .into_iter()
        .map(|(pid, (input, output))| AudioUse { chain: chain(pid, &processes), input, output })
        .collect())
}

/// The processes with an active session on one device; a session that will not say is left out.
unsafe fn active_pids(device: &IMMDevice) -> windows::core::Result<Vec<u32>> {
    let manager: IAudioSessionManager2 = device.Activate(CLSCTX_ALL, None)?;
    let sessions = manager.GetSessionEnumerator()?;
    let mut pids = Vec::new();
    for j in 0..sessions.GetCount()? {
        let Ok(session) = sessions.GetSession(j) else { continue };
        if session.GetState().ok() != Some(AudioSessionStateActive) {
            continue;
        }
        if let Ok(pid) = session.cast::<IAudioSessionControl2>().and_then(|s| s.GetProcessId()) {
            pids.push(pid);
        }
    }
    Ok(pids)
}

/// pid → (executable name, parent pid), from one snapshot of the running processes.
fn processes() -> windows::core::Result<HashMap<u32, (String, u32)>> {
    let mut all = HashMap::new();
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)?;
        let mut entry = PROCESSENTRY32W { dwSize: std::mem::size_of::<PROCESSENTRY32W>() as u32, ..Default::default() };
        let mut more = Process32FirstW(snapshot, &mut entry).is_ok();
        while more {
            let len = entry.szExeFile.iter().position(|&c| c == 0).unwrap_or(entry.szExeFile.len());
            all.insert(entry.th32ProcessID, (String::from_utf16_lossy(&entry.szExeFile[..len]), entry.th32ParentProcessID));
            more = Process32NextW(snapshot, &mut entry).is_ok();
        }
        let _ = CloseHandle(snapshot);
    }
    Ok(all)
}

/// The process's executable name, then its parent's, and on up (a dead parent's pid may have been
/// reused, so the walk stops at a few steps or at a loop).
fn chain(pid: u32, processes: &HashMap<u32, (String, u32)>) -> Vec<String> {
    let mut names = Vec::new();
    let mut pid = pid;
    while let Some((exe, parent)) = processes.get(&pid) {
        names.push(exe.to_ascii_lowercase());
        if names.len() == 8 || *parent == pid || *parent == 0 {
            break;
        }
        pid = *parent;
    }
    names
}

#[cfg(test)]
mod tests {
    use super::*;

    fn started() -> Event {
        Event::Started { source_id: "slack".into() }
    }

    #[test]
    fn a_call_is_recorded_by_itself_and_ended() {
        let mut call = Call::default();
        assert_eq!(call.on(&started(), true), [Command::Start("slack".into())]);
        assert_eq!(call.on(&Event::Quiet, true), [Command::Quiet]);
        assert_eq!(call.on(&Event::Resumed, true), [Command::Resume]);
        assert_eq!(call.shown(true).text, "Recording · Slack");
        assert_eq!(call.on(&Event::Ended, true), [Command::End]);
        assert!(!call.shown(true).live);
    }

    #[test]
    fn stopped_by_hand_stays_stopped_until_the_call_ends() {
        let mut call = Call::default();
        call.on(&started(), true);
        assert_eq!(call.stop(), [Command::End]);
        assert!(call.stop().is_empty());
        // Quiet and back again: the call goes on, the recording does not come back by itself.
        assert!(call.on(&Event::Quiet, true).is_empty());
        assert!(call.on(&Event::Resumed, true).is_empty());
        assert_eq!(call.shown(true).text, "In a call · Slack · recording stopped");
        // "Record" while quiet: a new file, held like any quiet call.
        call.on(&Event::Quiet, true);
        assert_eq!(call.record(), [Command::Start("slack".into()), Command::Quiet]);
        assert!(call.record().is_empty());
        call.on(&Event::Ended, true);
        // The next call is recorded by itself again.
        assert_eq!(call.on(&started(), true), [Command::Start("slack".into())]);
    }

    #[test]
    fn auto_capture_off_records_only_on_record() {
        let mut call = Call::default();
        assert!(call.on(&started(), false).is_empty());
        assert_eq!(call.shown(false).text, "In a call · Slack · auto-capture off");
        assert!(call.stop().is_empty());
        assert_eq!(call.record(), [Command::Start("slack".into())]);
        assert!(call.shown(false).recording);
        assert!(Call::default().record().is_empty()); // no call, nothing to record
    }

    #[test]
    fn chain_goes_up_through_parents_and_stops() {
        let processes: HashMap<u32, (String, u32)> = [
            (30, ("AudioService.exe".to_string(), 20)), // a browser's audio child
            (20, ("Chrome.exe".to_string(), 10)),
            (10, ("explorer.exe".to_string(), 0)),
            (7, ("a.exe".to_string(), 8)), // a reused parent pid making a loop
            (8, ("b.exe".to_string(), 7)),
            (9, ("self.exe".to_string(), 9)),
        ]
        .into();
        assert_eq!(chain(30, &processes), ["audioservice.exe", "chrome.exe", "explorer.exe"]);
        assert_eq!(chain(7, &processes).len(), 8);
        assert_eq!(chain(9, &processes), ["self.exe"]);
        assert!(chain(99, &processes).is_empty());
    }
}
