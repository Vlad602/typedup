//! "Transcribe a file…" (= the Mac's `FileImport`): an audio or video file the person picks, or drops
//! on the main window, becomes a recording. Its sound is written into the Recordings folder in use as
//! an .m4a of one AAC track, 48 kHz mono (one track of a recording of ours), named after the file; the
//! original is left as it is. Then it is queued for transcription, "Transcribe automatically" on or
//! off: the person asked for this one. One track is one side (`worker::read_sides`).
//!
//! It reads what Media Foundation reads: m4a, mp3, wav, wma, aac, flac, mp4, mov, avi, wmv, 3gp. Not
//! mkv, webm or ogg on every Windows: such a file is refused like one with no sound in it.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager};
use windows::core::HSTRING;
use typedup_core::language::{fill, tr};
use typedup_core::sides::{first_is_mix, Levels};
use windows::Win32::Media::MediaFoundation::{
    MFAudioFormat_AAC, MFAudioFormat_PCM, MFCreateAttributes, MFCreateSinkWriterFromURL, MFCreateSourceReaderFromURL, MFMediaType_Audio,
    MFStartup, MFTranscodeContainerType_MPEG4, MFSTARTUP_NOSOCKET, MF_MT_MAJOR_TYPE, MF_SOURCE_READER_FIRST_AUDIO_STREAM,
    MF_TRANSCODE_CONTAINERTYPE, MF_VERSION,
};
use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

use crate::{recorder, transcription, worker, writer};

/// One import at a time: the next file's name is looked for once this one's file is there.
static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

/// An import is going: an update waits for it (it would stop it, and the file would never appear).
pub fn busy() -> bool {
    matches!(ONE_AT_A_TIME.try_lock(), Err(std::sync::TryLockError::WouldBlock))
}

/// The main window's line about an import ("import-changed"): its text, none to take the line away;
/// `done`: the import is over (what is said then goes by itself after a while).
#[derive(Clone, Serialize)]
struct Told {
    text: String,
    done: bool,
}

fn tell(app: &AppHandle, text: String, done: bool) {
    let _ = app.emit("import-changed", Told { text, done });
}

/// The button by "Recent recordings": Windows' own open dialog, then the files.
#[tauri::command]
pub async fn transcribe_a_file(app: AppHandle) -> Result<(), String> {
    // The dialog runs on a thread of its own, owned by the main window (so it stays in front of it).
    let owner = app.get_webview_window("main").and_then(|w| w.hwnd().ok()).map(|h| h.0 as isize);
    let picked = std::thread::spawn(move || pick_files(owner)).join().map_err(|_| "the file dialog failed")?;
    import(&app, picked.unwrap_or_default());
    Ok(())
}

/// Files picked or dropped, one after another on a thread of their own: a long file takes a while,
/// and the window stays live.
pub fn import(app: &AppHandle, files: Vec<PathBuf>) {
    if files.is_empty() {
        return;
    }
    let app = app.clone();
    std::thread::spawn(move || {
        let turn = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
        let _ = app.emit("settings-changed", ()); // an open Settings says the update waits for the import
        let count = files.len();
        tell(&app, if count == 1 { tr("Importing a file…").to_string() } else { fill("Importing {} files…", &[&count]) }, false);
        let ready = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED).ok().and_then(|_| MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET)) };
        let mut failed = 0;
        for file in &files {
            let imported = match &ready {
                Ok(()) => one(&app, file),
                Err(error) => Err(error.to_string()),
            };
            // No names: the log carries none.
            match imported {
                Ok(seconds) => log::info!("[import] a file imported: {seconds:.0} s of sound, queued for transcription"),
                Err(error) => {
                    failed += 1;
                    log::warn!("[import] a file could not be read: {error}");
                }
            }
        }
        tell(&app, refused(failed, count), true);
        drop(turn);
        let _ = app.emit("settings-changed", ()); // …and that it no longer does
    });
}

/// What the window says of the files that could not be read; nothing when all could.
fn refused(failed: usize, count: usize) -> String {
    let needs = tr("Typed Up needs audio or video with sound in it.");
    match failed {
        0 => String::new(),
        1 if count == 1 => format!("{} {needs}", tr("That file could not be read.")),
        _ => format!("{} {needs}", fill("{} of {} files could not be read.", &[&failed, &count])),
    }
}

/// One file into the Recordings folder in use, then into the queue. Seconds of sound in it.
fn one(app: &AppHandle, source: &Path) -> Result<f64, String> {
    let folder = recorder::folder(app)?;
    std::fs::create_dir_all(&folder).map_err(|e| e.to_string())?;
    let stem = source.file_stem().unwrap_or_default().to_string_lossy().into_owned();
    // Taken: by a recording, or by a transcript left without its recording (the new recording would
    // be shown with that text and never get its own). A ".m4a.part" left by an import that was cut
    // short takes no name: imports go one at a time, so it is nobody's, and this one writes over it.
    let name = typedup_core::folders::import_name(&stem, |name| {
        ["m4a", "txt"].iter().any(|kind| folder.join(format!("{name}.{kind}")).exists())
    });
    // Under another name until it is whole: a half-written file is never in the list, which holds
    // every ".m4a" in the folder (`typedup_core::folders::recordings`).
    let (part, audio) = (folder.join(format!("{name}.m4a.part")), folder.join(format!("{name}.m4a")));
    let written = unsafe { convert(source, &part) }
        .map_err(|e| e.to_string())
        .and_then(|samples| if samples > 0 { Ok(samples) } else { Err("no sound in it".to_string()) })
        .and_then(|samples| std::fs::rename(&part, &audio).map(|_| samples).map_err(|e| e.to_string()));
    let samples = match written {
        Ok(samples) => samples,
        Err(error) => {
            let _ = std::fs::remove_file(&part);
            return Err(error);
        }
    };
    transcription::ask(app, &audio);
    Ok(samples as f64 / typedup_core::timeline::RATE as f64)
}

/// The stream of `source` to take the sound from: the first audio stream as Media Foundation lists
/// them (the one Windows' players play), except in a recording of ours. That has three audio tracks,
/// and Media Foundation lists a file's tracks last first: in one from a Mac (or from Windows
/// 0.1.0–0.1.1) its first is the system sound alone, without the owner's voice. So there the mix is
/// found by its sound, as the worker finds it (`worker::read_sides`).
unsafe fn sound_stream(source: &Path) -> windows::core::Result<u32> {
    let reader = MFCreateSourceReaderFromURL(&HSTRING::from(source.as_os_str()), None)?;
    let mut audio = Vec::new();
    for stream in 0u32.. {
        let Ok(kind) = reader.GetNativeMediaType(stream, 0) else { break }; // past the last stream
        audio.push(kind.GetGUID(&MF_MT_MAJOR_TYPE)? == MFMediaType_Audio);
    }
    drop(reader);
    if audio != [true, true, true] {
        return Ok(MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32);
    }
    let mut levels = [Levels::default(), Levels::default(), Levels::default()];
    for (stream, level) in levels.iter_mut().enumerate() {
        // A track that does not decode: not a recording of ours to look into, taken as any other file.
        if worker::read_stream(source, stream as u32, |samples| level.push(samples)).is_err() {
            return Ok(MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32);
        }
    }
    Ok(if first_is_mix(&levels[0].power, &levels[1].power, &levels[2].power) { 0 } else { 2 })
}

/// The sound of `source` (`sound_stream`) into `to` as one AAC track, 48 kHz mono; how many samples
/// it holds. Media Foundation must be started on the thread.
unsafe fn convert(source: &Path, to: &Path) -> windows::core::Result<i64> {
    let from = sound_stream(source)?; // first: a file that is not sound leaves nothing behind
    // ".part" tells Media Foundation nothing of the kind of file to write: said here.
    let mut attributes = None;
    MFCreateAttributes(&mut attributes, 1)?;
    let attributes =
        attributes.ok_or_else(|| windows::core::Error::new(windows::core::HRESULT(0x8000_4005u32 as i32), "no attributes"))?;
    attributes.SetGUID(&MF_TRANSCODE_CONTAINERTYPE, &MFTranscodeContainerType_MPEG4)?;
    let sink = MFCreateSinkWriterFromURL(&HSTRING::from(to.as_os_str()), None, &attributes)?;
    let stream = sink.AddStream(&writer::audio(&MFAudioFormat_AAC, 12_000)?)?;
    sink.SetInputMediaType(stream, &writer::audio(&MFAudioFormat_PCM, 96_000)?, None)?;
    sink.BeginWriting()?;
    let (mut written, mut failed) = (0i64, None);
    let mut block: Vec<i16> = Vec::new();
    // Any rate and any channels come as 48 kHz mono (`worker::read_stream`).
    worker::read_stream(source, from, |samples| {
        if failed.is_some() {
            return;
        }
        block.clear();
        block.extend(samples.iter().map(|s| (s.clamp(-1.0, 1.0) * 32767.0) as i16));
        match writer::sample(&block, written).and_then(|sample| sink.WriteSample(stream, &sample)) {
            Ok(()) => written += block.len() as i64,
            Err(error) => failed = Some(error),
        }
    })?;
    if let Some(error) = failed {
        return Err(error);
    }
    if written > 0 {
        sink.Finalize()?;
    }
    Ok(written)
}

/// Windows' own open dialog for audio and video, several files at once. None when cancelled.
fn pick_files(owner: Option<isize>) -> Option<Vec<PathBuf>> {
    use std::os::windows::ffi::OsStringExt;
    use windows::core::{w, PCWSTR};
    use windows::Win32::Foundation::HWND;
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoTaskMemFree, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE,
    };
    use windows::Win32::UI::Shell::Common::COMDLG_FILTERSPEC;
    use windows::Win32::UI::Shell::{
        FileOpenDialog, IFileOpenDialog, FOS_ALLOWMULTISELECT, FOS_FILEMUSTEXIST, FOS_FORCEFILESYSTEM, SIGDN_FILESYSPATH,
    };
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE).ok().ok()?;
        let dialog: IFileOpenDialog = CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER).ok()?;
        dialog.SetOptions(dialog.GetOptions().ok()? | FOS_ALLOWMULTISELECT | FOS_FILEMUSTEXIST | FOS_FORCEFILESYSTEM).ok()?;
        let _ = dialog.SetTitle(&HSTRING::from(tr("Transcribe a file")));
        let (sound, all) = (HSTRING::from(tr("Audio and video")), HSTRING::from(tr("All files")));
        let _ = dialog.SetFileTypes(&[
            COMDLG_FILTERSPEC {
                pszName: PCWSTR(sound.as_ptr()),
                pszSpec: w!("*.m4a;*.mp3;*.wav;*.wma;*.aac;*.flac;*.mp4;*.m4v;*.mov;*.avi;*.wmv;*.3gp"),
            },
            COMDLG_FILTERSPEC { pszName: PCWSTR(all.as_ptr()), pszSpec: w!("*.*") },
        ]);
        dialog.Show(owner.map(|h| HWND(h as *mut _))).ok()?; // an error is "Cancel"
        let items = dialog.GetResults().ok()?;
        let mut files = Vec::new();
        for index in 0..items.GetCount().ok()? {
            let text = items.GetItemAt(index).ok()?.GetDisplayName(SIGDN_FILESYSPATH).ok()?;
            files.push(PathBuf::from(std::ffi::OsString::from_wide(text.as_wide())));
            CoTaskMemFree(Some(text.0 as *const _));
        }
        Some(files)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The made-up call is a recording in the Mac's order: the mix is the file's first track, which
    /// Media Foundation lists last. A file of one track is taken as it is.
    #[test]
    fn a_recording_of_ours_is_taken_by_its_mix() {
        unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED).ok().unwrap();
            MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET).unwrap();
            let folder = Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../../tools/test-call"));
            assert_eq!(sound_stream(&folder.join("test-call.m4a")).unwrap(), 2);
            assert_eq!(sound_stream(&folder.join("one-track.m4a")).unwrap(), MF_SOURCE_READER_FIRST_AUDIO_STREAM.0 as u32);
        }
    }

    #[test]
    fn what_the_window_says_of_refused_files() {
        assert_eq!(refused(0, 2), "");
        assert!(refused(1, 1).starts_with("That file could not be read."));
        assert!(refused(1, 3).starts_with("1 of 3 files could not be read."));
    }

    /// A file of another kind than ours (a WAV, 44.1 kHz stereo, one second of a tone) comes out as
    /// Media Foundation writes a recording's track: one track, a second long, under the name given
    /// (which says nothing of its kind). And a file that is not sound is refused.
    #[test]
    fn a_file_of_another_rate_and_two_channels_becomes_one_track() {
        unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED).ok().unwrap();
            MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET).unwrap();
        }
        let base = std::env::temp_dir().join(format!("typedup-import-{}", std::process::id()));
        let (wav, part, text) = (base.with_extension("wav"), base.with_extension("m4a.part"), base.with_extension("txt"));
        let frames = 44_100u32;
        let mut bytes = Vec::new();
        bytes.extend(b"RIFF");
        bytes.extend((36 + frames * 4).to_le_bytes());
        bytes.extend(b"WAVEfmt ");
        bytes.extend(16u32.to_le_bytes());
        bytes.extend(1u16.to_le_bytes()); // PCM
        bytes.extend(2u16.to_le_bytes()); // channels
        bytes.extend(frames.to_le_bytes()); // a second
        bytes.extend((frames * 4).to_le_bytes());
        bytes.extend(4u16.to_le_bytes());
        bytes.extend(16u16.to_le_bytes());
        bytes.extend(b"data");
        bytes.extend((frames * 4).to_le_bytes());
        for n in 0..frames {
            let value = (((n % 100) as f32 / 100.0 * std::f32::consts::TAU).sin() * 8000.0) as i16; // 441 Hz
            bytes.extend(value.to_le_bytes());
            bytes.extend(value.to_le_bytes());
        }
        std::fs::write(&wav, bytes).unwrap();
        std::fs::write(&text, "not sound").unwrap();

        let written = unsafe { convert(&wav, &part) }.unwrap();
        let refused = unsafe { convert(&text, &base.with_extension("refused.part")) };
        let tracks = typedup_core::mp4::tracks(&mut std::fs::File::open(&part).unwrap()).unwrap();
        let seconds = typedup_core::mp4::seconds(&mut std::fs::File::open(&part).unwrap()).unwrap();
        for file in [&wav, &part, &text, &base.with_extension("refused.part")] {
            let _ = std::fs::remove_file(file);
        }
        eprintln!("imported: {written} samples, {} track(s), {seconds:.2} s", tracks.len());
        assert!((47_000..=49_500).contains(&written), "a second at 48 kHz: {written}");
        assert_eq!(tracks.len(), 1);
        assert!((0.9..=1.2).contains(&seconds), "{seconds}");
        assert!(refused.is_err(), "a text file is not sound");
    }
}
