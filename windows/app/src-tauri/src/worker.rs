//! Transcription in a process of its own (= the Mac's `TranscriptionWorker`): for each recording the
//! queue starts this app's own program with `--transcribe-worker`; it loads the model, transcribes the
//! one recording, writes the text and exits. The app never holds a model: a crash in whisper.cpp takes
//! down the transcription, not the app that may be recording a call, and all the memory goes back to
//! Windows when the worker exits.
//!
//! Windows' way of tying it to the app: a job object that ends its processes when its last handle
//! closes — the app's, whichever way the app goes (the Mac's worker watches its parent instead). It
//! runs below normal priority, so a call app on the same computer comes first. Its log lines come on
//! stderr; the app writes them into its own log.
//!
//! Each side is its own track and its own pass of Whisper (the Mac's `transcribeBySide`): its language
//! from its own speech, what Whisper wrote over its silence dropped, then the sides interleaved by
//! time. Until W2 every side is one voice: "room:1" is the owner, "call:1" the other side.

use std::collections::HashMap;
use std::io::{BufRead, BufReader};
use std::os::windows::io::AsRawHandle;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use typedup_core::repeats::drop_repeats;
use typedup_core::sides::{first_is_mix, is_hallucination, owner_label, probe_windows, settled, vote, Levels, Side};
use typedup_core::transcript::{interleave, render, side_lines, Word};
use whisper_rs::{DtwMode, DtwModelPreset, DtwParameters, FullParams, SamplingStrategy, WhisperContext, WhisperContextParameters};
use windows::core::{Interface, GUID, HSTRING, PCWSTR};
use windows::Win32::Foundation::HANDLE;
use windows::Win32::Media::MediaFoundation::{
    IMFMediaSource, IMFSample, MFAudioFormat_Float, MFCreateMediaType,
    MFCreateSourceReaderFromURL, MFMediaType_Audio, MFStartup, MFSTARTUP_NOSOCKET, MF_MT_MAJOR_TYPE, MF_MT_SUBTYPE,
    MF_MT_AUDIO_NUM_CHANNELS, MF_MT_AUDIO_SAMPLES_PER_SECOND, MF_SOURCE_READERF_ENDOFSTREAM, MF_SOURCE_READERF_ERROR,
    MF_SOURCE_READER_ALL_STREAMS, MF_SOURCE_READER_MEDIASOURCE, MF_VERSION,
};
use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows::Win32::System::Threading::{
    GetCurrentProcess, ProcessPowerThrottling, SetPriorityClass, SetProcessInformation, BELOW_NORMAL_PRIORITY_CLASS, CREATE_NO_WINDOW,
    NORMAL_PRIORITY_CLASS, PROCESS_POWER_THROTTLING_CURRENT_VERSION, PROCESS_POWER_THROTTLING_EXECUTION_SPEED,
    PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION, PROCESS_POWER_THROTTLING_STATE,
};

pub const ARGUMENT: &str = "--transcribe-worker";
/// A pause longer than this breaks one side's line, so the other side's can slot in (as on the Mac).
const LINE_GAP: f64 = 1.5;

// MARK: - The app's side

/// Transcribes one recording in a worker and returns the text (empty: no speech). `progress` hears the
/// whole job's percent as the worker tells it; `call_on`: a call or a recording is on (the worker then
/// gives way to it). On a graphics card when there is one; failed there (a driver, its memory), the
/// same recording again on the processor. `prompt`: the words from Settings for Whisper
/// (`sides::prompt`), or empty. `built_in`: Settings' "Use built-in graphics".
pub fn transcribe(
    model: &Path,
    audio: &Path,
    prompt: &str,
    built_in: bool,
    progress: impl Fn(u8) + Send + Sync + 'static,
    call_on: impl Fn() -> bool,
) -> Result<String, String> {
    let progress = Arc::new(progress);
    match run(model, audio, prompt, false, built_in, progress.clone(), &call_on) {
        Err((error, true)) => {
            log::warn!("[transcribe] {error} on the graphics card; again on the processor");
            run(model, audio, prompt, true, false, progress, &call_on).map_err(|(error, _)| error)
        }
        done => done.map_err(|(error, _)| error),
    }
}

/// One worker process, on the processor alone when `cpu`; otherwise on a graphics card when there is
/// one, built into the processor too when `built_in`. An error says whether it was on a graphics card.
fn run(
    model: &Path,
    audio: &Path,
    prompt: &str,
    cpu: bool,
    built_in: bool,
    progress: Arc<impl Fn(u8) + Send + Sync + 'static>,
    call_on: &impl Fn() -> bool,
) -> Result<String, (String, bool)> {
    let out = std::env::temp_dir().join(format!("typedup-{}.txt", std::process::id()));
    let limit = time_limit(audio);
    let exe = std::env::current_exe().map_err(|e| (format!("the transcription process did not start: {e}"), false))?;
    let mut child = Command::new(exe)
        .arg(ARGUMENT)
        .args([Path::new("--audio"), audio, Path::new("--out"), out.as_path(), Path::new("--model"), model])
        .args(cpu.then_some("--cpu"))
        .args(built_in.then_some(BUILT_IN))
        .args(if prompt.is_empty() { None } else { Some(["--prompt", prompt]) }.into_iter().flatten())
        // Again on the processor: Vulkan's drivers off as well, in case it was one of them that failed.
        .envs(cpu.then_some(("VK_LOADER_DRIVERS_DISABLE", "*")))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .creation_flags(CREATE_NO_WINDOW.0 | BELOW_NORMAL_PRIORITY_CLASS.0)
        .spawn()
        .map_err(|e| (format!("the transcription process did not start: {e}"), false))?;
    match job() {
        Some(job) => {
            if let Err(error) = unsafe { AssignProcessToJobObject(job, HANDLE(child.as_raw_handle())) } {
                log::warn!("[transcribe] the process is not tied to the app: {error}");
            }
        }
        None => log::warn!("[transcribe] no job object: the process is not tied to the app"),
    }
    log::info!("[transcribe] process {} started below normal priority; time limit {} min", child.id(), limit.as_secs() / 60);
    let started = Instant::now();
    // Its lines, as they come (read to the end: a full pipe would stop it). Progress goes to the window,
    // and into the log at each tenth.
    let on_gpu = Arc::new(AtomicBool::new(false));
    let told = on_gpu.clone();
    let lines = child.stderr.take().map(|stderr| {
        std::thread::spawn(move || {
            let mut tenth = 0;
            for line in BufReader::new(stderr).split(b'\n').map_while(Result::ok) {
                let line = String::from_utf8_lossy(&line);
                let Some((side, percent, overall)) = typedup_core::progress::parse(&line) else {
                    if line.starts_with(VULKAN_LINE) || line.starts_with(GPU_LINE) {
                        told.store(true, Ordering::Relaxed);
                    } else if line.starts_with(CPU_LINE) {
                        told.store(false, Ordering::Relaxed);
                    }
                    log::info!("[transcribe] {}", line.trim_end());
                    continue;
                };
                (*progress)(overall);
                if overall / 10 > tenth {
                    tenth = overall / 10;
                    log::info!("[transcribe] {overall}% ({side} side {percent}%) after {} s", started.elapsed().as_secs());
                }
            }
        })
    });
    let mut low = true; // as started
    let status = loop {
        if call_on() != low {
            low = !low;
            set_priority(&child, low);
        }
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) if started.elapsed() < limit => std::thread::sleep(Duration::from_millis(500)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };
    if let Some(lines) = lines {
        let _ = lines.join();
    }
    let seconds = started.elapsed().as_secs();
    log::info!("[transcribe] process ended after {seconds} s: {}", status.map_or("stopped by the time limit".into(), |s| s.to_string()));
    let result = match status {
        None => Err(format!("the transcription process took longer than {} min and was stopped", limit.as_secs() / 60)),
        Some(status) if !status.success() => {
            Err(format!("the transcription process ended with code {:#x} after {seconds} s", status.code().unwrap_or(-1)))
        }
        Some(_) => std::fs::read_to_string(&out).map_err(|_| "the transcription process finished without a transcript".to_string()),
    };
    let _ = std::fs::remove_file(&out);
    result.map_err(|error| (error, on_gpu.load(Ordering::Relaxed)))
}

/// Below normal only while a call or a recording is on: the call comes first, and the rest of the time
/// the transcription runs at full speed (2026-11-30: idle, it crawled until the next call).
fn set_priority(child: &Child, low: bool) {
    let class = if low { BELOW_NORMAL_PRIORITY_CLASS } else { NORMAL_PRIORITY_CLASS };
    match unsafe { SetPriorityClass(HANDLE(child.as_raw_handle()), class) } {
        Ok(()) => log::info!("[transcribe] priority {}", if low { "below normal: a call is on" } else { "normal: no call" }),
        Err(error) => log::warn!("[transcribe] priority not changed: {error}"),
    }
}

/// Generous — a net for a worker that hangs, not a deadline: half an hour plus six times the call. A
/// processor types a side up in about one to two lengths of the call (2026-11-27), a slow one slower.
/// shortcut: the length from the file's size (three tracks of 96 kbit/s, `writer.rs`); read the
/// duration instead if the bit rate ever varies.
fn time_limit(audio: &Path) -> Duration {
    let seconds = std::fs::metadata(audio).map_or(3_600, |m| m.len() / 36_000);
    // A one-track file (`import.rs`) is a third of the size for its length: its length as the file says it.
    let said = std::fs::File::open(audio).ok().and_then(|mut f| typedup_core::mp4::seconds(&mut f)).unwrap_or(0.0);
    let seconds = seconds.max(said as u64);
    Duration::from_secs(30 * 60 + 6 * seconds)
}

/// The app's job object: what is in it ends when the app does.
fn job() -> Option<HANDLE> {
    static JOB: OnceLock<Option<usize>> = OnceLock::new();
    let raw = JOB.get_or_init(|| unsafe {
        let job = CreateJobObjectW(None, PCWSTR::null()).ok()?;
        let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(
            job,
            JobObjectExtendedLimitInformation,
            &limits as *const _ as *const std::ffi::c_void,
            std::mem::size_of_val(&limits) as u32,
        )
        .ok()?;
        Some(job.0 as usize) // kept open for the app's life, on purpose
    });
    raw.map(|raw| HANDLE(raw as *mut _))
}

/// What the worker says about where it runs. From the first two on, until the third, a failure is tried
/// again on the processor (`run`): Vulkan and its driver are in play, even before a card is found.
const VULKAN_LINE: &str = "device: looking for a graphics card";
const GPU_LINE: &str = "device: graphics card ";
const CPU_LINE: &str = "device: the processor";
/// The worker's argument for Settings' "Use built-in graphics".
const BUILT_IN: &str = "--built-in-graphics";

/// The graphics card to run on: its place among ggml's graphics devices (whisper.cpp's `gpu_device`) and
/// its name. A separate card; graphics built into the processor only when `allow_built_in` (Settings,
/// off unless switched on: it may well be slower than the processor itself, and it draws the screen) —
/// `typedup_core::graphics::pick`. The ones left out are named in the log. None without a card, without
/// its driver, and in a build without Vulkan (Arm64).
fn graphics_card(allow_built_in: bool) -> Option<(i32, String)> {
    use whisper_rs::whisper_rs_sys as ggml;
    let mut devices = Vec::new(); // each graphics device: whether it is built into the processor, its name
    for i in 0..unsafe { ggml::ggml_backend_dev_count() } {
        let device = unsafe { ggml::ggml_backend_dev_get(i) };
        let kind = unsafe { ggml::ggml_backend_dev_type(device) };
        let built_in = kind == ggml::ggml_backend_dev_type_GGML_BACKEND_DEVICE_TYPE_IGPU;
        if built_in || kind == ggml::ggml_backend_dev_type_GGML_BACKEND_DEVICE_TYPE_GPU {
            let name = unsafe { std::ffi::CStr::from_ptr(ggml::ggml_backend_dev_description(device)) }.to_string_lossy().into_owned();
            devices.push((built_in, if built_in { format!("{name}, built into the processor") } else { name }));
        }
    }
    let built_in: Vec<bool> = devices.iter().map(|(built_in, _)| *built_in).collect();
    let picked = typedup_core::graphics::pick(&built_in, allow_built_in);
    for (i, (_, name)) in devices.iter().enumerate() {
        if Some(i) != picked {
            eprintln!("device: {name}, not used");
        }
    }
    picked.map(|i| (i as i32, devices.swap_remove(i).1))
}

/// Processor cores, not their hyper-threads: ggml's threads wait for each other by spinning (under
/// MSVC without a pause), and two on one core hold each other up.
fn physical_cores() -> usize {
    use windows::Win32::System::SystemInformation::{
        GetLogicalProcessorInformationEx, RelationProcessorCore, SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX,
    };
    let fallback = std::thread::available_parallelism().map_or(1, |n| n.get());
    unsafe {
        let mut length = 0u32;
        let _ = GetLogicalProcessorInformationEx(RelationProcessorCore, None, &mut length); // asks the size
        let mut buffer = vec![0u64; (length as usize).div_ceil(8)]; // u64: the records' alignment
        let base = buffer.as_mut_ptr() as *mut u8;
        if GetLogicalProcessorInformationEx(RelationProcessorCore, Some(base as *mut _), &mut length).is_err() {
            return fallback;
        }
        // One record a core, each of its own size (read unaligned: nothing promises a record's alignment).
        let (mut offset, mut cores) = (0usize, 0usize);
        while offset + 8 <= length as usize {
            let record = base.add(offset) as *const SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX;
            let size = std::ptr::addr_of!((*record).Size).read_unaligned() as usize;
            if size == 0 {
                break;
            }
            offset += size;
            cores += 1;
        }
        if cores == 0 { fallback } else { cores }
    }
}

// MARK: - The worker's side

/// Does the worker's job, if this process was started as one: its exit code. First thing in `main`,
/// before anything of Tauri — a worker is not a second copy of the app.
pub fn run_if_asked() -> Option<i32> {
    let args: Vec<std::ffi::OsString> = std::env::args_os().collect();
    if !args.iter().any(|a| a.to_str() == Some(ARGUMENT)) {
        return None;
    }
    let value = |name: &str| args.iter().position(|a| a.to_str() == Some(name)).and_then(|i| args.get(i + 1)).map(PathBuf::from);
    let (Some(audio), Some(out), Some(model)) = (value("--audio"), value("--out"), value("--model")) else {
        eprintln!("started without what it needs");
        return Some(64);
    };
    eprintln!("power throttling: {}", unthrottle());
    // Switches are looked for before `--prompt` only (the app puts it last): its value is the person's
    // own words, and "--cpu" typed into Vocabulary is not a switch.
    let switches = &args[..args.iter().position(|a| a.to_str() == Some("--prompt")).unwrap_or(args.len())];
    let cpu = switches.iter().any(|a| a.to_str() == Some("--cpu"));
    let built_in = switches.iter().any(|a| a.to_str() == Some(BUILT_IN));
    if built_in {
        eprintln!("built-in graphics: allowed");
    }
    let prompt = value("--prompt").map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
    if !prompt.is_empty() {
        eprintln!("vocabulary: {} words", prompt.split(", ").count());
    }
    let done = transcribe_file(&model, &audio, &prompt, cpu, built_in).and_then(|text| std::fs::write(&out, text).map_err(|e| format!("{}: {e}", out.display())));
    Some(match done {
        Ok(()) => 0,
        Err(error) => {
            eprintln!("failed: {error}");
            1
        }
    })
}

/// Out of Windows 11's power throttling (EcoQoS): a windowless process below normal priority is put on
/// efficiency cores at low clocks while the computer is otherwise idle. For the whole process: ggml's
/// threads follow it, none sets its own.
fn unthrottle() -> String {
    let state = PROCESS_POWER_THROTTLING_STATE {
        Version: PROCESS_POWER_THROTTLING_CURRENT_VERSION,
        ControlMask: PROCESS_POWER_THROTTLING_EXECUTION_SPEED | PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION,
        StateMask: 0, // controlled and off: never throttled
    };
    let size = std::mem::size_of_val(&state) as u32;
    match unsafe { SetProcessInformation(GetCurrentProcess(), ProcessPowerThrottling, &state as *const _ as *const std::ffi::c_void, size) } {
        Ok(()) => "off (execution speed and timer resolution)".into(),
        Err(error) => format!("could not be turned off: {error}"),
    }
}

fn transcribe_file(model: &Path, audio: &Path, prompt: &str, cpu: bool, built_in: bool) -> Result<String, String> {
    let started = Instant::now();
    let mut sides = read_sides(audio).map_err(|e| format!("reading the recording: {e}"))?;
    sides.iter_mut().for_each(|(_, side)| side.finish());
    // "room 12 s, call 30 s"; a file of the person's own: "file 40 s".
    let each = |seconds: fn(&Side) -> f64| {
        sides.iter().map(|(name, side)| format!("{name} {:.0} s", seconds(side))).collect::<Vec<_>>().join(", ")
    };
    eprintln!("by side: talk {}; tracks read in {} s", each(Side::talk_seconds), started.elapsed().as_secs());
    eprintln!("audio: {}", each(Side::seconds));
    if sides.iter().all(|(_, side)| side.threshold.is_none()) {
        eprintln!("no speech on any track");
        return Ok(String::new());
    }
    whisper_rs::install_logging_hooks(); // whisper.cpp's own chatter stays out of the log
    let loading = Instant::now();
    // Word times from the attention of the model's alignment heads (DTW) — what the Mac's WhisperKit
    // does; whisper.cpp's own token times put a segment's first words at its start. Flash attention
    // stays off: DTW needs it off, and on a processor it was the slower (2026-11-27, `01-decisions.md`).
    let dtw = DtwParameters { mode: DtwMode::ModelPreset { model_preset: DtwModelPreset::LargeV3Turbo }, ..Default::default() };
    // A graphics card when there is one (Vulkan, the x64 build), unless the app asked again on the
    // processor (`--cpu`, after a failure on the card). Said before the model goes onto it: a failure
    // from here on is tried again on the processor (`run`).
    if !cpu {
        eprintln!("{VULKAN_LINE}");
    }
    let gpu = if cpu { None } else { graphics_card(built_in) };
    match &gpu {
        Some((_, card)) => eprintln!("{GPU_LINE}{card}"),
        None => eprintln!("{CPU_LINE}"),
    }
    let settings = WhisperContextParameters {
        dtw_parameters: dtw,
        use_gpu: gpu.is_some(),
        gpu_device: gpu.as_ref().map_or(0, |(index, _)| *index),
        ..Default::default()
    };
    let context = WhisperContext::new_with_params(model, settings).map_err(|e| format!("the speech model: {e}"))?;
    // Each core, at most 8 (more hardly helps): the process runs below normal while a call is on
    // (`set_priority`). On a graphics card they do what is left on the processor.
    let threads = physical_cores().clamp(1, 8);
    eprintln!("model loaded in {:.1} s", loading.elapsed().as_secs_f64());
    // Why it is as fast as it is: the numbers that decide the threads and the model.
    eprintln!(
        "machine: {}; {} core(s), {} logical; {}; {threads} thread(s)",
        crate::diagnostics::processor(),
        physical_cores(),
        std::thread::available_parallelism().map_or(0, |n| n.get()),
        crate::diagnostics::cpu_features()
    );
    eprintln!("memory: {}", crate::diagnostics::memory());
    eprintln!(
        "model: {}, {} MB",
        model.file_name().unwrap_or_default().to_string_lossy(),
        std::fs::metadata(model).map_or(0, |m| m.len() / 1_000_000)
    );
    eprintln!("whisper.cpp: {}", whisper_rs::print_system_info().trim());
    // The language first, on the whole track (`speech_only`); then each side loses its long silences.
    let (mut languages, mut held) = (vec![None; sides.len()], None::<String>);
    for ((name, side), chosen) in sides.iter_mut().zip(&mut languages) {
        let name = *name;
        if side.threshold.is_none() {
            continue;
        }
        let (voted, language) = language(&context, side, name, held.as_deref(), threads);
        held = held.or(voted);
        *chosen = language;
        let whole = side.seconds();
        side.shorten();
        eprintln!("{name}: Whisper reads {:.0} s of {whole:.0} s (long silences dropped)", side.seconds());
    }
    // The job's percent: each side read weighs its audio's length.
    let total = sides.iter().filter(|(_, s)| s.threshold.is_some()).map(|(_, s)| s.seconds()).sum::<f64>();
    let mut before = 0.0;
    let (mut lines, mut room_language) = (Vec::new(), None);
    for ((name, side), language) in sides.iter_mut().zip(languages) {
        let name = *name;
        if side.threshold.is_none() {
            eprintln!("{name}: no speech on its track");
            continue;
        }
        let (words, used) = recognize(&context, side, name, language.as_deref(), prompt, threads, (before, total))?;
        before += side.seconds();
        if name == "room" {
            room_language = used;
        }
        side.samples = Vec::new(); // ~230 MB an hour, no longer needed
        // A word Whisper repeats over noise ("и и и и и и"): the first stays.
        let recognized = words.len();
        let words = drop_repeats(words);
        if words.len() < recognized {
            eprintln!("{name}: {} repeated word(s) dropped", recognized - words.len());
        }
        let speakers = vec![format!("{name}:1"); words.len()];
        lines.extend(side_lines(&words, &speakers, LINE_GAP));
    }
    // The owner is the room's voice: "Me" in the language they spoke (a name from Settings: W3). A file
    // of the person's own has no room: its one side is "Speaker 1", never "Me" (nobody's microphone).
    let names = HashMap::from([("room:1".to_string(), owner_label(room_language.as_deref()).to_string())]);
    eprintln!("by side: done in {} s", started.elapsed().as_secs());
    Ok(render(&interleave(&lines), &names))
}

/// The language for a side: voted on by windows of its own speech; undecided → the other side's, if
/// that one was voted. Unlike the Mac there is no "Whisper decides as it goes": whisper.cpp decides
/// once, from the first 30 s of the track — its least telling part — so the surest window says.
/// Returns (what the vote held, what to use).
fn language(context: &WhisperContext, side: &Side, name: &str, other: Option<&str>, threads: usize) -> (Option<String>, Option<String>) {
    let (speech, started) = (side.speech_only(), Instant::now());
    let mut detected = Vec::new();
    if let Ok(mut state) = context.create_state() {
        for window in probe_windows(&speech) {
            if state.pcm_to_mel(window, threads).is_err() {
                continue;
            }
            if let Ok((id, probabilities)) = state.lang_detect(0, threads) {
                if let (Some(code), Some(&p)) = (whisper_rs::get_lang_str(id), probabilities.get(id as usize)) {
                    detected.push((code.to_string(), p));
                }
            }
            if settled(&detected, other) {
                break;
            }
        }
    }
    let (voted, note) = vote(&detected);
    eprintln!("language ({name}): {note}; in {} s", started.elapsed().as_secs());
    if voted.is_some() {
        return (voted.clone(), voted);
    }
    if let Some(other) = other {
        eprintln!("language ({name}): taking {other} from the other side");
        return (None, Some(other.to_string()));
    }
    let surest = detected.iter().max_by(|a, b| a.1.total_cmp(&b.1)).map(|(code, _)| code.clone());
    eprintln!("language ({name}): {}", surest.as_deref().map_or("left to Whisper".into(), |c| format!("{c}, the surest window")));
    (None, surest)
}

/// Whisper over one side's track: its words with their times, and the language it was read in.
fn recognize(
    context: &WhisperContext,
    side: &Side,
    name: &str,
    language: Option<&str>,
    prompt: &str,
    threads: usize,
    (before, total): (f64, f64),
) -> Result<(Vec<Word>, Option<String>), String> {
    let mut state = context.create_state().map_err(|e| format!("the speech model: {e}"))?;
    let mut params = FullParams::new(SamplingStrategy::Greedy { best_of: 5 });
    params.set_n_threads(threads as i32);
    params.set_language(Some(language.unwrap_or("auto")));
    params.set_token_timestamps(true);
    params.set_print_progress(false);
    params.set_print_realtime(false);
    params.set_print_special(false);
    params.set_print_timestamps(false);
    // shortcut: whisper-rs 0.16 has no `carry_initial_prompt`, so the words stay in Whisper's context
    // only until about 220 tokens of what it read push them out; set it once whisper-rs exposes it.
    if !prompt.is_empty() {
        params.set_initial_prompt(prompt);
    }
    let seconds = side.seconds();
    let (side_name, mut last) = (name.to_string(), None::<(i32, Instant)>);
    // On each change, at most once a second (the last step always): the app reads it (`transcribe`).
    params.set_progress_callback_safe(move |percent: i32| {
        if last.is_some_and(|(p, at)| p == percent || (percent < 100 && at.elapsed() < Duration::from_secs(1))) {
            return;
        }
        last = Some((percent, Instant::now()));
        let overall = typedup_core::progress::overall(before, seconds, total, percent);
        eprintln!("{}", typedup_core::progress::line(&side_name, percent.clamp(0, 100) as u8, overall));
    });
    let started = Instant::now();
    state.full(params, &side.samples).map_err(|e| format!("{name}: {e}"))?;
    let used = whisper_rs::get_lang_str(state.full_lang_id_from_state()).map(str::to_string);
    let end_of_text = context.token_eot();
    let (mut words, mut dropped) = (Vec::new(), 0);
    for segment in state.as_iter() {
        // Times in what Whisper read (no long silences, `Side::shorten`); onto the track at the end.
        let (start, end) = (segment.start_timestamp() as f64 / 100.0, segment.end_timestamp() as f64 / 100.0);
        // Tokens into words: a token that starts with a space starts a word. Bytes first — a letter
        // can be split between two tokens.
        let mut pieces: Vec<(Vec<u8>, f64, f64)> = Vec::new();
        for i in 0..segment.n_tokens() {
            let Some(token) = segment.get_token(i) else { continue };
            if token.token_id() >= end_of_text {
                continue; // times, language, start and end: the decoder's own
            }
            let Ok(bytes) = token.to_bytes() else { continue };
            let data = token.token_data();
            // DTW's time is where the token is said; without it, whisper.cpp's own estimate.
            let (t0, t1) = if data.t_dtw >= 0 { (data.t_dtw, data.t_dtw) } else { (data.t0, data.t1) };
            let (t0, t1) = (t0 as f64 / 100.0, t1 as f64 / 100.0);
            match pieces.last_mut() {
                Some(word) if !bytes.starts_with(b" ") => {
                    word.0.extend_from_slice(bytes);
                    word.2 = t1;
                }
                _ => pieces.push((bytes.to_vec(), t0, t1)),
            }
        }
        let text = segment.to_str_lossy().map(|t| t.into_owned()).unwrap_or_default();
        if is_hallucination(&text, pieces.len(), segment.no_speech_probability()) {
            continue;
        }
        if !side.has_speech(side.track_time(start), side.track_time(end)) {
            dropped += 1;
            continue;
        }
        for (bytes, t0, t1) in pieces {
            let text = String::from_utf8_lossy(&bytes).into_owned();
            if text.trim().is_empty() {
                continue;
            }
            // whisper.cpp's token times are rough: one off its segment takes the segment's.
            let s = if (start..=end).contains(&t0) { t0 } else { start };
            let e = if (s..=end).contains(&t1) { t1 } else { end };
            // A word keeps the length Whisper heard: one across a dropped silence would span it.
            let at = side.track_time(s);
            words.push(Word { text, start: at, end: at + (e - s) });
        }
    }
    eprintln!(
        "{name}: {} words in {} s ({}), {dropped} segment(s) over silence dropped",
        words.len(),
        started.elapsed().as_secs(),
        used.as_deref().unwrap_or("?")
    );
    let taken = started.elapsed().as_secs_f64();
    eprintln!("{name} side: {seconds:.0} s of audio in {taken:.0} s, {:.2}× realtime", seconds / taken.max(0.001));
    eprintln!("{name} side: worker {}", crate::diagnostics::own_memory());
    Ok((words, used))
}

/// Tracks 2 (the microphone: the room) and 3 (the system sound: the call) — a contract, `writer.rs` —
/// decoded by Media Foundation into the two sides' levels and 16 kHz sound, as they come: an hour at
/// 48 kHz would not fit in memory. Media Foundation lists a file's tracks in an order of its own, the
/// reverse of the file's (2026-11-27, 2026-11-30), and nothing it says ties a stream to a track; files
/// of 0.1.0–0.1.1 hold the Mac's order on disk, later ones its reverse (`writer.rs`). So the mix is
/// found by its sound (`first_is_mix`), and the room is the middle stream either way. Each stream is read by a reader of its own.
///
/// One track: a file of the person's own ("Transcribe a file…", `import.rs`). The whole of it is one
/// side, "file".
fn read_sides(audio: &Path) -> windows::core::Result<Vec<(&'static str, Side)>> {
    unsafe {
        CoInitializeEx(None, COINIT_MULTITHREADED).ok()?;
        MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET)?;
        let streams = stream_count(audio)?;
        if streams == 1 {
            eprintln!("tracks: one, the whole file is one side");
            let mut whole = Side::new();
            read_stream(audio, 0, |samples| whole.push(samples))?;
            return Ok(vec![("file", whole)]);
        }
        if streams != 3 {
            return Err(windows::core::Error::new(windows::core::HRESULT(0x8000_4005u32 as i32), &format!("{streams} tracks, not 1 or 3")));
        }
        // The outer two are read twice (levels first, then the call's sound) rather than holding a third
        // track at 16 kHz: decoding is seconds an hour, the sound ~230 MB.
        let mut room = Side::new();
        read_stream(audio, 1, |samples| room.push(samples))?;
        let (mut first, mut last) = (Levels::default(), Levels::default());
        read_stream(audio, 0, |samples| first.push(samples))?;
        read_stream(audio, 2, |samples| last.push(samples))?;
        let call_stream = if first_is_mix(&first.power, &room.levels.power, &last.power) { 2 } else { 0 };
        eprintln!("tracks: the mix is the reader's stream {}", 2 - call_stream);
        let mut call = Side::new();
        read_stream(audio, call_stream, |samples| call.push(samples))?;
        Ok(vec![("room", room), ("call", call)])
    }
}

pub(crate) unsafe fn read_stream(audio: &Path, stream: u32, mut f: impl FnMut(&[f32])) -> windows::core::Result<()> {
    let reader = MFCreateSourceReaderFromURL(&HSTRING::from(audio.as_os_str()), None)?;
    reader.SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS.0 as u32, false)?;
    reader.SetStreamSelection(stream, true)?;
    // 48 kHz mono, as `writer.rs` writes. Sound of another rate or with more channels (a file being
    // imported, `import.rs`) is brought to it by Media Foundation's reader itself.
    let float = MFCreateMediaType()?;
    float.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio)?;
    float.SetGUID(&MF_MT_SUBTYPE, &MFAudioFormat_Float)?;
    float.SetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND, 48_000)?;
    float.SetUINT32(&MF_MT_AUDIO_NUM_CHANNELS, 1)?;
    reader.SetCurrentMediaType(stream, None, &float)?;
    loop {
        let (mut flags, mut sample) = (0u32, None::<IMFSample>);
        reader.ReadSample(stream, 0, None, Some(&mut flags as *mut u32), None, Some(&mut sample as *mut _))?;
        if flags & MF_SOURCE_READERF_ERROR.0 as u32 != 0 {
            return Err(windows::core::Error::new(windows::core::HRESULT(0x8000_4005u32 as i32), "the file could not be read"));
        }
        if let Some(sample) = sample {
            let buffer = sample.ConvertToContiguousBuffer()?;
            let (mut data, mut length) = (std::ptr::null_mut(), 0u32);
            buffer.Lock(&mut data, None, Some(&mut length as *mut u32))?;
            f(std::slice::from_raw_parts(data as *const f32, length as usize / 4));
            buffer.Unlock()?;
        }
        if flags & MF_SOURCE_READERF_ENDOFSTREAM.0 as u32 != 0 {
            return Ok(());
        }
    }
}

unsafe fn stream_count(audio: &Path) -> windows::core::Result<u32> {
    let reader = MFCreateSourceReaderFromURL(&HSTRING::from(audio.as_os_str()), None)?;
    let mut raw = std::ptr::null_mut();
    reader.GetServiceForStream(MF_SOURCE_READER_MEDIASOURCE.0 as u32, &GUID::zeroed(), &IMFMediaSource::IID, &mut raw)?;
    IMFMediaSource::from_raw(raw).CreatePresentationDescriptor()?.GetStreamDescriptorCount()
}
