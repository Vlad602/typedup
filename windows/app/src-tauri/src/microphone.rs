//! Settings' "Microphone (your voice)" (the Mac's picker): the system default or one connected
//! microphone, kept in `settings.json`; and "Test": the picked microphone's level for a few seconds,
//! so one sees it hears. Nothing is played back. The test never runs during a recording.

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use serde::Serialize;
use tauri::{AppHandle, Emitter};
use typedup_core::language::tr;
use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

use crate::audio::{self, Stream};
use crate::settings::{load, update};

#[derive(Serialize)]
pub struct Device {
    id: String,
    name: String,
}

#[derive(Serialize)]
pub struct Microphones {
    /// None: the system default.
    selected: Option<String>,
    devices: Vec<Device>,
}

/// Off the window's thread, with COM of its own (as the folder picker in `settings.rs`).
fn on_own_thread<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Result<T, String> {
    std::thread::spawn(move || {
        let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
        f()
    })
    .join()
    .map_err(|_| "failed".to_string())
}

/// Listed afresh each time Settings asks (a microphone plugged in or out since).
#[tauri::command]
pub async fn microphones(app: AppHandle) -> Result<Microphones, String> {
    let devices = on_own_thread(audio::microphones)?.map_err(|e| e.to_string())?;
    Ok(Microphones {
        selected: load(&app).microphone,
        devices: devices.into_iter().map(|(id, name)| Device { id, name }).collect(),
    })
}

/// From the next recording on (one going on keeps its microphone).
#[tauri::command]
pub fn set_microphone(app: AppHandle, id: Option<String>) -> Result<(), String> {
    log::info!("[settings] microphone: {}", if id.is_some() { "a chosen device" } else { "system default" });
    update(&app, |s| s.microphone = id)
}

/// The test going on; a new number stops the one before.
static TEST: AtomicU64 = AtomicU64::new(0);
const TEST_LENGTH: Duration = Duration::from_secs(10);

/// "Test": the level of the microphone `id` (None: the default) as `microphone-level` events, 0 to 1,
/// for 10 s; then `microphone-test-ended`. Refused during a recording, and stops when one starts.
#[tauri::command]
pub fn test_microphone(app: AppHandle, id: Option<String>) -> Result<(), String> {
    if crate::recorder::recording(&app) {
        return Err(tr("Not during a recording.").into());
    }
    let mine = TEST.fetch_add(1, Ordering::SeqCst) + 1;
    std::thread::spawn(move || {
        let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
        let result = Stream::microphone(id.as_deref()).map(|(mut stream, _)| {
            let started = Instant::now();
            while TEST.load(Ordering::SeqCst) == mine && started.elapsed() < TEST_LENGTH && !crate::recorder::recording(&app) {
                std::thread::sleep(Duration::from_millis(50));
                let mut peak = 0i32;
                if stream.drain(|_, samples| peak = samples.iter().fold(peak, |p, &s| p.max((s as i32).abs()))).is_err() {
                    break; // unplugged mid-test
                }
                let _ = app.emit_to("settings", "microphone-level", level(peak));
            }
        });
        if let Err(error) = &result {
            log::warn!("[settings] microphone test: {error}");
        }
        if TEST.load(Ordering::SeqCst) == mine {
            let _ = app.emit_to("settings", "microphone-test-ended", result.err().map(|_| tr("The microphone did not open.")));
        }
    });
    Ok(())
}

#[tauri::command]
pub fn stop_microphone_test() {
    TEST.fetch_add(1, Ordering::SeqCst);
}

/// A peak sample as the meter shows it: -60 dB and below empty, full scale full.
fn level(peak: i32) -> f32 {
    let db = 20.0 * (peak.max(1) as f32 / 32_768.0).log10();
    ((db + 60.0) / 60.0).clamp(0.0, 1.0)
}

#[cfg(test)]
mod tests {
    #[test]
    fn level() {
        assert_eq!(super::level(0), 0.0);
        assert!(super::level(32_767) > 0.999);
        assert!((super::level(328) - 0.333).abs() < 0.01, "-40 dB: a third");
    }
}
