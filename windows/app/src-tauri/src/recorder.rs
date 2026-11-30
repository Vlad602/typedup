//! Recording a call (= `Sources/Recorder/CallRecorder.swift`): the detector's events drive one thread.
//! Started → both streams and a new file "Meeting YYYY-MM-DD, HH.MM.m4a" in Recordings; while the call
//! is quiet the audio is held in memory, not written (the Mac's rule #15): it comes back → the held
//! audio goes into the same file, no gap; it ends → the held audio is dropped, no dead tail.
//! A stream that fails mid-call (headphones unplugged) is opened again; meanwhile its track is
//! silence. The file is finished on every way out — an unfinished .m4a does not play.

use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use tauri::{AppHandle, Manager};
use typedup_core::level::MicLevel;
use typedup_core::timeline::{index_at, Track};
use windows::Win32::Media::MediaFoundation::{MFStartup, MFSTARTUP_NOSOCKET, MF_VERSION};
use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

use crate::audio::{self, Stream};
use crate::{detect, transcription};
use crate::writer::Writer;

#[derive(Debug, PartialEq)]
pub enum Command {
    Start(String),
    Quiet,
    Resume,
    End,
}

pub struct Recorder {
    commands: Mutex<Sender<Command>>,
    /// True while a file is open: quitting waits for it to be finished.
    busy: Arc<(Mutex<bool>, Condvar)>,
}

const STEP: Duration = Duration::from_millis(20);
/// A stream that has sent nothing for this long is taken as silent up to then.
const LAG: i64 = 4_800; // 100 ms at 48 kHz
const REOPEN: Duration = Duration::from_secs(2);

pub fn start(app: &AppHandle) -> Recorder {
    let (commands, received) = mpsc::channel();
    let busy = Arc::new((Mutex::new(false), Condvar::new()));
    let (app, flag) = (app.clone(), busy.clone());
    std::thread::spawn(move || {
        // Media Foundation once for the thread's life: never shut down under a writer still being released.
        let ready = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED).ok().and_then(|_| MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET)) };
        if let Err(error) = ready {
            return log::error!("[record] off: {error}");
        }
        while let Ok(command) = received.recv() {
            let Command::Start(source) = command else { continue };
            *flag.0.lock().unwrap() = true;
            match record(&app, &received, &source) {
                Ok(path) => transcription::add(&app, path),
                Err(error) => {
                    log::error!("[record] {error}");
                    detect::not_recorded(&app);
                }
            }
            *flag.0.lock().unwrap() = false;
            flag.1.notify_all();
        }
    });
    Recorder { commands: Mutex::new(commands), busy }
}

pub fn send(app: &AppHandle, command: Command) {
    let _ = app.state::<Recorder>().commands.lock().unwrap().send(command);
}

/// Before the app quits: the recording, if any, is ended and its file finished (up to a few seconds).
pub fn finish(app: &AppHandle) {
    let recorder = app.state::<Recorder>();
    let _ = recorder.commands.lock().unwrap().send(Command::End);
    let (lock, done) = &*recorder.busy;
    let _ = done.wait_timeout_while(lock.lock().unwrap(), Duration::from_secs(5), |busy| *busy);
}

/// The finished file, to be transcribed.
fn record(app: &AppHandle, commands: &Receiver<Command>, source: &str) -> Result<PathBuf, String> {
    let path = new_file(app).map_err(|e| format!("no file: {e}"))?;
    let name = path.file_name().unwrap_or_default().to_string_lossy().into_owned();
    log::info!("[record] opening the streams for {name}");
    let picked = crate::settings::load(app).microphone; // applies to new recordings, as on the Mac
    let mut other = open_other();
    let (mut microphone, mut follows) = open_microphone(picked.as_deref());
    let start = audio::now();
    let mut writer = Writer::create(&path).map_err(|e| format!("{name}: {e}"))?;
    log::info!("[record] started {name} ({source})");

    let (mut system, mut voice) = (Track::new(start), Track::new(start));
    let mut level = MicLevel::default(); // the microphone in the mix only; tracks 2 and 3 stay raw
    let (mut taken, mut held, mut quiet) = (0i64, Vec::<[Vec<i16>; 3]>::new(), false);
    let (mut reopened, mut looked) = (Instant::now(), Instant::now());
    let result = (|| -> windows::core::Result<()> {
        loop {
            let ending = match commands.recv_timeout(STEP) {
                Ok(Command::Quiet) => {
                    quiet = true;
                    false
                }
                Ok(Command::Resume) => {
                    quiet = false;
                    // One write a track: thousands of small ones could outlast the capture buffers.
                    let joined: [Vec<i16>; 3] = std::array::from_fn(|t| held.iter().flat_map(|b| b[t].iter().copied()).collect());
                    held.clear();
                    writer.write([&joined[0][..], &joined[1][..], &joined[2][..]])?;
                    false
                }
                Ok(Command::End) | Err(RecvTimeoutError::Disconnected) => true,
                Ok(Command::Start(_)) | Err(RecvTimeoutError::Timeout) => false,
            };
            for (stream, track, label) in [(&mut other, &mut system, "the other side"), (&mut microphone, &mut voice, "microphone")] {
                if let Some(s) = stream {
                    if let Err(error) = s.drain(|time, samples| track.place(time, samples)) {
                        log::warn!("[record] {label}: {error}; opening it again");
                        *stream = None;
                    }
                }
            }
            // The system default: a new default (a headset plugged in) is taken up, as on the Mac.
            if !ending && follows && looked.elapsed() >= REOPEN {
                looked = Instant::now();
                if microphone.as_ref().is_some_and(|m| audio::default_microphone().is_some_and(|d| d != m.device)) {
                    log::info!("[record] the default microphone changed");
                    microphone = None;
                }
            }
            if !ending && (other.is_none() || microphone.is_none()) && reopened.elapsed() >= REOPEN {
                reopened = Instant::now();
                other = other.take().or_else(open_other);
                if microphone.is_none() {
                    (microphone, follows) = open_microphone(picked.as_deref());
                }
            }
            // Ending: all that has come goes in, the shorter track filled out; else up to 100 ms ago.
            let due = if ending { system.end().max(voice.end()) } else { index_at(audio::now() - start) - LAG };
            system.pad_to(due);
            voice.pad_to(due);
            let ready = system.end().min(voice.end()) - taken;
            if ready > 0 {
                let (s, v) = (system.take(ready as usize), voice.take(ready as usize));
                taken += ready;
                let block = [level.mix(&v, &s), v, s];
                if quiet {
                    held.push(block); // after a quiet call ends, dropped with the rest
                } else {
                    writer.write([&block[0][..], &block[1][..], &block[2][..]])?;
                }
            }
            if ending {
                return Ok(());
            }
        }
    })();
    let seconds = writer.seconds();
    let finished = writer.finish();
    let size = std::fs::metadata(&path).map_or(0, |m| m.len());
    log::info!("[record] {name}: file finished ({:.1} MB){}", size as f64 / 1e6, finished.as_ref().err().map_or(String::new(), |e| format!(", with an error: {e}")));
    for (stream, label) in [(&other, "the other side"), (&microphone, "the microphone")] {
        if let Some(stream) = stream {
            log::info!("[record] {label}: {stream}");
        }
    }
    log::info!(
        "[record] {name}: {seconds:.0} s; dropped after the call {:.0} s; moved: the other side {:?}, the microphone {:?}",
        held.iter().map(|b| b[0].len()).sum::<usize>() as f64 / 48_000.0,
        system.moves,
        voice.moves
    );
    let (average, max) = level.summary();
    log::info!("[record] {name}: the microphone in the mix: gain while speaking {average:+.1} dB on average, {max:+.1} dB at most");
    result.and(finished).map(|_| path).map_err(|e| format!("{name}: {e}"))
}

/// A stream, or none (logged): the call is recorded with what there is.
fn open_other() -> Option<Stream> {
    match Stream::other_side() {
        Ok((stream, how)) => {
            let device = audio::default_device_name(windows::Win32::Media::Audio::eRender);
            log::info!("[record] the other side: {how}; the default device: {device}");
            Some(stream)
        }
        Err(error) => {
            log::warn!("[record] the other side: {error}");
            None
        }
    }
}

/// The microphone, or none (logged); and whether it is the system default (then followed).
fn open_microphone(picked: Option<&str>) -> (Option<Stream>, bool) {
    match Stream::microphone(picked) {
        Ok((stream, default)) => {
            log::info!("[record] microphone: {}", if default { "system default" } else { "picked in Settings" });
            (Some(stream), default)
        }
        Err(error) => {
            log::warn!("[record] microphone: {error}");
            (None, picked.is_none())
        }
    }
}

/// A recording is going on (the microphone test in Settings stands aside for it).
pub fn recording(app: &AppHandle) -> bool {
    *app.state::<Recorder>().busy.0.lock().unwrap()
}

/// Where the recordings and their transcripts go: the folder chosen in Settings, or the default one.
/// A chosen folder that is not there now (a drive unplugged) gives the default: a call is not lost.
pub fn folder(app: &AppHandle) -> Result<PathBuf, String> {
    match crate::settings::load(app).recordings_folder {
        Some(chosen) if chosen.is_dir() => Ok(chosen),
        _ => default_folder(app),
    }
}

/// Every folder recordings may be in: the one new ones go to, the default one, the chosen one even when
/// it is not there now, and those left in Settings before (`typedup_core::folders`).
pub fn folders(app: &AppHandle) -> Result<Vec<PathBuf>, String> {
    let saved = crate::settings::load(app);
    let now = [folder(app)?, default_folder(app)?];
    Ok(typedup_core::folders::distinct(now.into_iter().chain(saved.recordings_folder).chain(saved.past_folders)))
}

/// %LOCALAPPDATA%\app.typedup.windows\Recordings.
pub fn default_folder(app: &AppHandle) -> Result<PathBuf, String> {
    Ok(app.path().app_local_data_dir().map_err(|e| e.to_string())?.join("Recordings"))
}

/// A new file in Recordings named after the local time, as on the Mac: "Meeting 2026-11-27, 14.30.m4a",
/// then " (2)", " (3)"… if taken.
fn new_file(app: &AppHandle) -> Result<PathBuf, String> {
    let folder = folder(app)?;
    std::fs::create_dir_all(&folder).map_err(|e| e.to_string())?;
    let t = unsafe { windows::Win32::System::SystemInformation::GetLocalTime() };
    let base = format!("Meeting {:04}-{:02}-{:02}, {:02}.{:02}", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute);
    let free = |name: &str| !folder.join(format!("{name}.m4a")).exists();
    let name = std::iter::once(base.clone())
        .chain((2..).map(|n| format!("{base} ({n})")))
        .find(|name| free(name))
        .unwrap();
    Ok(folder.join(format!("{name}.m4a")))
}
