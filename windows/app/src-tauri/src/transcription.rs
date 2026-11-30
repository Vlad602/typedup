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

use crate::{models, recorder, worker};

pub struct Queue {
    add: Mutex<Sender<PathBuf>>,
    retry_model: Mutex<Sender<()>>,
    state: Arc<Mutex<State>>,
}

#[derive(Default)]
pub struct State {
    pub model: Model,
    pub running: Option<PathBuf>,
    /// How far the running one is, in percent of the whole job (None: not told yet).
    pub progress: Option<u8>,
    /// Failed in this run: tried again by "Retry", or at the next start.
    pub failed: HashSet<PathBuf>,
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
    for audio in left_over(app) {
        let _ = add.send(audio);
    }
    let (retry_model, retried) = mpsc::channel();
    let state = Arc::new(Mutex::new(State::default()));
    let (app, shared) = (app.clone(), state.clone());
    std::thread::spawn(move || {
        let model = models::ready(&app, &shared, &retried);
        for audio in waiting {
            change(&app, &shared, |s| (s.running, s.progress) = (Some(audio.clone()), None));
            let (told, held, path) = (app.clone(), shared.clone(), audio.clone());
            let progress = move |percent| progress(&told, &held, &path, percent);
            let done = transcribe(&model, &audio, progress, || crate::detect::in_call(&app));
            change(&app, &shared, |s| {
                (s.running, s.progress) = (None, None);
                if !done {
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
    state.lock().unwrap().progress = Some(percent);
    let _ = app.emit("transcription-progress", Progress { path: audio.to_string_lossy().into_owned(), percent });
}

/// A recording just finished.
pub fn add(app: &AppHandle, audio: PathBuf) {
    log::debug!("[transcribe] queued {}", typedup_core::diagnostics::shown_name(&audio.file_name().unwrap_or_default().to_string_lossy()));
    let _ = app.state::<Queue>().add.lock().unwrap().send(audio);
    let _ = app.emit("recordings-changed", ());
}

/// "Retry" on a failed one; anything else is already queued, done or going.
pub fn retry(app: &AppHandle, audio: &Path) {
    let queue = app.state::<Queue>();
    if queue.state.lock().unwrap().failed.remove(audio) {
        log::info!("[transcribe] Retry pressed");
        let _ = queue.add.lock().unwrap().send(audio.to_path_buf());
        let _ = app.emit("recordings-changed", ());
    }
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
        _ if s.running.is_some() => Some("It can be installed after the transcription."),
        Model::Checking | Model::Downloading(_) => Some("It can be installed once speech recognition is ready."),
        _ => None,
    })
}

fn transcribe(model: &Path, audio: &Path, progress: impl Fn(u8) + Send + 'static, call_on: impl Fn() -> bool) -> bool {
    let name = audio.file_name().unwrap_or_default().to_string_lossy().into_owned();
    let name = typedup_core::diagnostics::shown_name(&name);
    let started = std::time::Instant::now();
    if !audio.exists() {
        log::info!("[transcribe] {name}: gone before its turn");
        return true;
    }
    log::info!("[transcribe] {name}");
    match worker::transcribe(model, audio, progress, call_on).and_then(|text| save(audio, &text)) {
        Ok(()) => log::info!("[transcribe] {name}: done in {} s", started.elapsed().as_secs()),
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
    std::fs::write(&part, text).and_then(|_| std::fs::rename(&part, &txt)).map_err(|e| format!("{}: {e}", txt.display()))
}

/// Recordings without a transcript, in every Recordings folder, oldest first.
fn left_over(app: &AppHandle) -> Vec<PathBuf> {
    let files = recorder::folders(app).map(|f| typedup_core::folders::recordings(&f)).unwrap_or_default();
    let mut found: Vec<_> = files
        .into_iter()
        .filter(|p| !p.with_extension("txt").exists())
        .map(|p| (std::fs::metadata(&p).and_then(|m| m.modified()).ok(), p))
        .collect();
    found.sort();
    if !found.is_empty() {
        log::info!("[transcribe] {} recording(s) left without a transcript", found.len());
    }
    found.into_iter().map(|(_, p)| p).collect()
}
