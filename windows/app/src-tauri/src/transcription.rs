//! What gets transcribed, and when (= the Mac's `TranscriptionQueue`): each finished recording, one at
//! a time, in order, in a process of its own (`worker.rs`); at the start, the recordings the last run
//! left without a transcript (a failed one is so tried again). The text goes next to its recording:
//! "Meeting ….m4a" → "Meeting ….txt" (the Mac's rule: the files of one recording lie together).
//! What it is doing is kept for the list of recordings (`recordings.rs`), which is told of each change.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};

use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager};
use typedup_core::language::tr;

use crate::{models, recorder, worker};

pub struct Queue {
    add: Mutex<Sender<PathBuf>>,
    retry_model: Mutex<Sender<()>>,
    state: Arc<Mutex<State>>,
}

#[derive(Default)]
pub struct State {
    pub model: Model,
    /// None as soon as it is stopped: its process then goes within a moment (`worker::run`).
    pub running: Option<PathBuf>,
    /// How far the running one is, in percent of the whole job (None: not told yet).
    pub progress: Option<u8>,
    /// Failed in this run: tried again by "Retry", or at the next start.
    pub failed: HashSet<PathBuf>,
    /// Sent to the queue and not taken yet. A recording in none of these is left for "Transcribe"
    /// ("Transcribe automatically" off).
    pub queued: HashSet<PathBuf>,
}

#[derive(Default, Clone, Copy, PartialEq)]
pub enum Model {
    /// Looking for it on the disk, or reaching the server.
    #[default]
    Checking,
    Downloading(u64),
    /// Not downloaded (no connection): tried again in a while, or by "Retry".
    Missing,
    Ready,
}

pub fn start(app: &AppHandle) -> Queue {
    let (add, waiting) = mpsc::channel();
    let state = Arc::new(Mutex::new(State::default()));
    for audio in left_over(app) {
        state.lock().unwrap().queued.insert(audio.clone());
        let _ = add.send(audio);
    }
    let (retry_model, retried) = mpsc::channel();
    let (app, shared) = (app.clone(), state.clone());
    std::thread::spawn(move || {
        let model = models::ready(&app, &shared, &retried);
        for audio in waiting {
            let mut wanted = false;
            change(&app, &shared, |s| {
                wanted = s.queued.remove(&audio);
                if wanted {
                    (s.running, s.progress) = (Some(audio.clone()), None);
                }
            });
            if !wanted {
                continue; // stopped before its turn
            }
            let (told, held, path) = (app.clone(), shared.clone(), audio.clone());
            let progress = move |percent| progress(&told, &held, &path, percent);
            let saved = crate::settings::load(&app);
            let prompt = typedup_core::sides::prompt(&saved.vocabulary);
            let stopped = || shared.lock().unwrap().running.is_none();
            let done = transcribe(&model, &audio, &prompt, saved.built_in_graphics, progress, stopped);
            change(&app, &shared, |s| {
                let stopped = s.running.is_none();
                (s.running, s.progress) = (None, None);
                if !done && !stopped {
                    s.failed.insert(audio.clone());
                }
            });
        }
    });
    Queue { add: Mutex::new(add), retry_model: Mutex::new(retry_model), state }
}

/// Changes what the queue is doing, and tells the list.
pub fn change(app: &AppHandle, state: &Mutex<State>, f: impl FnOnce(&mut State)) {
    f(&mut state.lock().unwrap());
    let _ = app.emit("recordings-changed", ());
    let _ = app.emit("settings-changed", ()); // the model's row in Settings
}

#[derive(Clone, Serialize)]
struct Progress {
    path: String,
    percent: u8,
}

/// How far the running one is: the main window's row hears it by an event of its own, not a new look
/// at every recording.
fn progress(app: &AppHandle, state: &Mutex<State>, audio: &Path, percent: u8) {
    {
        let mut state = state.lock().unwrap();
        if state.running.is_none() {
            return; // stopped; its last lines
        }
        state.progress = Some(percent);
    }
    let _ = app.emit("transcription-progress", Progress { path: audio.to_string_lossy().into_owned(), percent });
}

/// A recording just finished: queued, or left for "Transcribe" while "Transcribe automatically" is off.
pub fn add(app: &AppHandle, audio: PathBuf) {
    if !crate::settings::load(app).auto_transcribe {
        log::info!("[transcribe] a recording left for Transcribe (transcribe automatically is off)");
        let _ = crate::settings::update(app, |s| {
            s.transcribe_when_asked.retain(|p| still_there(p)); // so the list does not grow for ever
            s.transcribe_when_asked.push(audio);
        });
        let _ = app.emit("recordings-changed", ());
        return;
    }
    if enqueue(app, &audio) {
        log::debug!("[transcribe] queued {}", typedup_core::diagnostics::shown_name(&audio.file_name().unwrap_or_default().to_string_lossy()));
    }
}

/// "Retry" on a failed one, or "Transcribe" on one left for it.
pub fn retry(app: &AppHandle, audio: &Path) {
    let failed = app.state::<Queue>().state.lock().unwrap().failed.remove(audio);
    if ask(app, audio) {
        log::info!("[transcribe] {} pressed", if failed { "Retry" } else { "Transcribe" });
    }
}

/// "Stop transcribing", of one running or waiting: left for "Transcribe", at the next start too.
pub fn stop(app: &AppHandle, audio: &Path) {
    let queue = app.state::<Queue>();
    let mut stopped = false;
    change(app, &queue.state, |s| {
        let running = s.running.as_deref() == Some(audio);
        if running {
            (s.running, s.progress) = (None, None);
        }
        stopped = s.queued.remove(audio) || running;
    });
    if !stopped {
        return; // done in the meantime
    }
    log::info!("[transcribe] Stop pressed");
    let _ = crate::settings::update(app, |s| {
        s.transcribe_requested.retain(|p| p != audio);
        s.transcribe_when_asked.retain(|p| p != audio && still_there(p));
        s.transcribe_when_asked.push(audio.to_path_buf());
    });
}

/// The person asked for this one (a click on its row, or a file of their own, `import.rs`): queued,
/// "Transcribe automatically" on or off. False: there already, going or done.
pub fn ask(app: &AppHandle, audio: &Path) -> bool {
    let asked = enqueue(app, audio);
    if asked {
        // Kept, so a quit before its turn queues it at the next start, the switch on or off.
        let _ = crate::settings::update(app, |s| {
            s.transcribe_when_asked.retain(|p| p != audio);
            if !s.transcribe_requested.iter().any(|p| p == audio) {
                s.transcribe_requested.push(audio.to_path_buf());
            }
        });
    }
    asked
}

/// Into the queue, unless it is there already, going or done (a double click, or "Transcribe" in the
/// moment before a finished recording is added): false then.
fn enqueue(app: &AppHandle, audio: &Path) -> bool {
    if audio.with_extension("txt").exists() {
        return false;
    }
    let queue = app.state::<Queue>();
    {
        let mut state = queue.state.lock().unwrap();
        if state.running.as_deref() == Some(audio) || !state.queued.insert(audio.to_path_buf()) {
            return false;
        }
    }
    let _ = queue.add.lock().unwrap().send(audio.to_path_buf());
    let _ = app.emit("recordings-changed", ());
    true
}

/// "Retry" on the model's line: try the download now.
pub fn retry_model(app: &AppHandle) {
    let _ = app.state::<Queue>().retry_model.lock().unwrap().send(());
}

pub fn with_state<T>(app: &AppHandle, f: impl FnOnce(&State) -> T) -> T {
    f(&app.state::<Queue>().state.lock().unwrap())
}

/// A transcription or the model's download is going: an update waits for it (it would stop it).
pub fn busy(app: &AppHandle) -> bool {
    update_waits(app).is_some()
}

/// What an update waits for here, as the Settings line says it.
pub fn update_waits(app: &AppHandle) -> Option<&'static str> {
    with_state(app, |s| match s.model {
        _ if s.running.is_some() => Some(tr("It can be installed after the transcription.")),
        Model::Checking | Model::Downloading(_) => Some(tr("It can be installed once speech recognition is ready.")),
        _ => None,
    })
}

fn transcribe(
    model: &Path,
    audio: &Path,
    prompt: &str,
    built_in: bool,
    progress: impl Fn(u8) + Send + Sync + 'static,
    stopped: impl Fn() -> bool,
) -> bool {
    let name = audio.file_name().unwrap_or_default().to_string_lossy().into_owned();
    let name = typedup_core::diagnostics::shown_name(&name);
    let started = std::time::Instant::now();
    if !audio.exists() {
        log::info!("[transcribe] {name}: gone before its turn");
        return true;
    }
    if audio.with_extension("txt").exists() {
        return true; // stopped and asked for again in the moment it was done
    }
    log::info!("[transcribe] {name}");
    match worker::transcribe(model, audio, prompt, built_in, progress, &stopped).and_then(|text| save(audio, &text)) {
        Ok(()) => log::info!("[transcribe] {name}: done in {} s", started.elapsed().as_secs()),
        Err(_) if stopped() => log::info!("[transcribe] {name}: stopped after {} s", started.elapsed().as_secs()),
        Err(error) => {
            log::error!("[transcribe] {name}: {error}; tried again by Retry or at the next start");
            return false;
        }
    }
    true
}

/// The text beside the recording, whole or not at all: a half-written one would count as done.
fn save(audio: &Path, text: &str) -> Result<(), String> {
    let (part, txt) = (audio.with_extension("txt.part"), audio.with_extension("txt"));
    // No path in the error: it goes to the log, and a file of the person's own carries their name for it.
    std::fs::write(&part, text).and_then(|_| std::fs::rename(&part, &txt)).map_err(|e| format!("the transcript was not saved: {e}"))
}

/// A file still there, or one whose folder cannot be reached now (a drive unplugged): its entry in a
/// list of the settings is kept. Only a file gone from a folder that is there is dropped.
fn still_there(path: &Path) -> bool {
    path.exists() || !path.parent().is_some_and(Path::is_dir)
}

/// Recordings without a transcript, in every Recordings folder, oldest first. While "Transcribe
/// automatically" is off, and for one finished while it was (`Saved::transcribe_when_asked`), only those
/// "Transcribe" was clicked for (`Saved::transcribe_requested`; done and gone ones are dropped here).
fn left_over(app: &AppHandle) -> Vec<PathBuf> {
    let wanted = |p: &Path| !p.with_extension("txt").exists() && still_there(p);
    let saved = crate::settings::load(app);
    if !saved.transcribe_requested.iter().all(|p| wanted(p.as_path())) {
        let _ = crate::settings::update(app, |s| s.transcribe_requested.retain(|p| wanted(p.as_path())));
    }
    let files = recorder::folders(app).map(|f| typedup_core::folders::recordings(&f)).unwrap_or_default();
    let mut found: Vec<_> = files
        .into_iter()
        .filter(|p| !p.with_extension("txt").exists())
        .filter(|p| {
            (saved.auto_transcribe && !saved.transcribe_when_asked.contains(p)) || saved.transcribe_requested.contains(p)
        })
        .map(|p| (std::fs::metadata(&p).and_then(|m| m.modified()).ok(), p))
        .collect();
    found.sort();
    if !found.is_empty() {
        log::info!("[transcribe] {} recording(s) left without a transcript", found.len());
    }
    found.into_iter().map(|(_, p)| p).collect()
}
