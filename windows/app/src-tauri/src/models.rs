//! The speech model (= the Mac's `ModelSetup`): whisper.cpp's large-v3-turbo, 5-bit. Not the Mac's
//! model — WhisperKit's has no build for whisper.cpp, and turbo (4 decoder layers instead of 32) is
//! what a laptop's processor, without the Mac's Neural Engine, types a call up with in good time.
//! Downloaded once, at the start, into the app's data folder, from a fixed revision, and kept only if
//! it is exactly that file (size and SHA-256). No connection: tried again every 10 minutes, or at once by "Retry". The app
//! never loads it — only the transcription process (`worker.rs`) does.

use std::io::{Read, Write};
use std::path::PathBuf;
use std::sync::mpsc::Receiver;
use std::sync::Mutex;
use std::time::Duration;

use sha2::{Digest, Sha256};
use tauri::{AppHandle, Manager};
use typedup_core::language::{fill, tr};

use crate::transcription::{self, Model, State};

const NAME: &str = "ggml-large-v3-turbo-q5_0.bin";
const URL: &str =
    "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin";
pub const BYTES: u64 = 574_041_195;
const SHA256: &str = "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2";
const RETRY: Duration = Duration::from_secs(600);

/// The model's row in Settings, in the Mac's words (`SpeechModelRow.line` in `SettingsView.swift`).
#[derive(serde::Serialize, Debug, PartialEq)]
pub struct Line {
    pub text: String,
    /// Downloading: how far, for a bar that knows it. None with `bar`: a bar that does not.
    pub percent: Option<u64>,
    pub bar: bool,
    /// Offers "Retry".
    pub failed: bool,
}

pub fn line(model: Model) -> Line {
    let (text, percent, bar, failed) = match model {
        Model::Checking => (tr("Checking…").to_string(), None, true, false),
        Model::Downloading(p) => (fill("Downloading: {}% of {} MB", &[&p, &(BYTES / 1_000_000)]), Some(p), true, false),
        Model::Ready => (tr("Ready · Whisper large-v3-turbo").to_string(), None, false, false),
        Model::Missing => (tr("Speech recognition isn’t downloaded yet. No internet?").to_string(), None, false, true),
    };
    Line { text, percent, bar, failed }
}

/// The model's file once it is on the computer; downloads it first if needed. Blocks until it has it.
/// What it is doing goes to the list of recordings (its line above the list), and an update waits
/// while it looks or downloads (as on the Mac), not between tries.
pub fn ready(app: &AppHandle, state: &Mutex<State>, retried: &Receiver<()>) -> PathBuf {
    loop {
        transcription::change(app, state, |s| s.model = Model::Checking);
        match fetch(app, state) {
            Ok(path) => {
                transcription::change(app, state, |s| s.model = Model::Ready);
                return path;
            }
            Err(error) => log::warn!("[model] {error}; trying again in 10 min"),
        }
        transcription::change(app, state, |s| s.model = Model::Missing);
        let _ = retried.recv_timeout(RETRY);
        while retried.try_recv().is_ok() {} // "Retry" pressed more than once
    }
}

fn fetch(app: &AppHandle, state: &Mutex<State>) -> Result<PathBuf, String> {
    let folder = app.path().app_local_data_dir().map_err(|e| e.to_string())?.join("Models");
    let path = folder.join(NAME);
    // Its hash was checked when it came, and only a file that passed is given this name: not read
    // through again at every start (574 MB at each sign-in); the disk is trusted, the network is not.
    if std::fs::metadata(&path).is_ok_and(|m| m.len() == BYTES) {
        log::debug!("[model] on the disk");
        return Ok(path);
    }
    std::fs::create_dir_all(&folder).map_err(|e| format!("{}: {e}", folder.display()))?;
    log::info!("[model] downloading the speech model ({} MB)", BYTES / 1_000_000);
    // TLS as the updater has it (ring); whoever comes first installs it.
    let _ = rustls::crypto::ring::default_provider().install_default();
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(60)) // each read, not the whole download
        .build()
        .map_err(|e| e.to_string())?;
    let mut response = client.get(URL).send().and_then(|r| r.error_for_status()).map_err(|e| format!("download: {e}"))?;
    // shortcut: a broken download starts over; resume it (Range) if colleagues' connections need it.
    let part = folder.join(format!("{NAME}.part"));
    let mut file = std::fs::File::create(&part).map_err(|e| format!("{}: {e}", part.display()))?;
    let (mut hash, mut got, mut percent) = (Sha256::new(), 0u64, 0);
    transcription::change(app, state, |s| s.model = Model::Downloading(0));
    let mut buffer = vec![0u8; 1 << 16];
    loop {
        let n = response.read(&mut buffer).map_err(|e| format!("download: {e}"))?;
        if n == 0 {
            break;
        }
        hash.update(&buffer[..n]);
        file.write_all(&buffer[..n]).map_err(|e| format!("{}: {e}", part.display()))?;
        got += n as u64;
        if got * 100 / BYTES > percent {
            percent = got * 100 / BYTES;
            transcription::change(app, state, |s| s.model = Model::Downloading(percent.min(99)));
            if percent % 10 == 0 {
                log::info!("[model] {percent}%");
            }
        }
    }
    file.sync_all().map_err(|e| format!("{}: {e}", part.display()))?;
    drop(file);
    let digest: String = hash.finalize().iter().map(|b| format!("{b:02x}")).collect();
    if got != BYTES || digest != SHA256 {
        let _ = std::fs::remove_file(&part);
        return Err(format!("the download is not the model ({got} bytes, SHA-256 {digest})"));
    }
    std::fs::rename(&part, &path).map_err(|e| format!("{}: {e}", path.display()))?;
    log::info!("[model] ready");
    Ok(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn says_the_same_as_the_mac() {
        assert_eq!(line(Model::Downloading(37)), Line { text: "Downloading: 37% of 574 MB".into(), percent: Some(37), bar: true, failed: false });
        assert_eq!(line(Model::Checking), Line { text: "Checking…".into(), percent: None, bar: true, failed: false });
        assert_eq!(line(Model::Ready), Line { text: "Ready · Whisper large-v3-turbo".into(), percent: None, bar: false, failed: false });
        let missing = line(Model::Missing);
        assert!(missing.failed && !missing.bar && missing.text.ends_with("No internet?"));
    }
}
