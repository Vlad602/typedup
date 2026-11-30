//! The two streams of a call as WASAPI gives them — 48 kHz mono 16-bit, whatever the devices use
//! (Windows converts: AUTOCONVERTPCM), each packet with its QPC time in 100 ns for the timeline:
//! - the other side: everything played on the computer except this app's own processes (process
//!   loopback, Windows 10 2004 and later); where that is missing, the default output device's loopback
//!   (the app plays nothing during a call, so it is the same sound) — the Mac's tap on "all but us";
//! - the microphone: the one picked in Settings, or the default input device (followed when it changes,
//!   `recorder.rs`).

use std::sync::mpsc;
use std::time::Duration;

use windows::core::{implement, Interface, Ref, HRESULT};
use windows::Win32::Media::Audio::{
    eCapture, eConsole, eRender, ActivateAudioInterfaceAsync, EDataFlow, IMMDevice, DEVICE_STATE_ACTIVE, AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY,
    AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR, IActivateAudioInterfaceAsyncOperation,
    IActivateAudioInterfaceCompletionHandler, IActivateAudioInterfaceCompletionHandler_Impl, IAudioCaptureClient,
    IAudioClient, IMMDeviceEnumerator, MMDeviceEnumerator, AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_SHAREMODE_SHARED,
    AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM, AUDCLNT_STREAMFLAGS_LOOPBACK, AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
    AUDIOCLIENT_ACTIVATION_PARAMS, AUDIOCLIENT_ACTIVATION_PARAMS_0, AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK,
    AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS, PROCESS_LOOPBACK_MODE_EXCLUDE_TARGET_PROCESS_TREE,
    VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK, WAVEFORMATEX, WAVE_FORMAT_PCM,
};
use windows::Win32::System::Com::StructuredStorage::PROPVARIANT;
use windows::Win32::Devices::FunctionDiscovery::PKEY_Device_FriendlyName;
use windows::Win32::System::Com::{CoCreateInstance, CoTaskMemFree, IAgileObject, IAgileObject_Impl, BLOB, CLSCTX_ALL, STGM_READ};
use windows::Win32::System::Variant::VT_BLOB;

pub struct Stream {
    client: IAudioClient,
    capture: IAudioCaptureClient,
    zeros: Vec<i16>,
    /// What came, for the log: samples, packets Windows marked as following a gap, the first and last
    /// packet's time — so "audio over time" and lost data show (a device whose clock runs off, a
    /// reader too slow).
    samples: u64,
    breaks: u64,
    span: Option<(i64, i64)>,
    /// Samples Windows marked silent, and the loudest one that came: a side of only zeros is a side
    /// Windows gave nothing of (the Mac's "loudest exact zeros").
    silent: u64,
    peak: u16,
    /// Where the next packet should start, for a packet with a wrong time.
    next: Option<i64>,
    /// The device's id (empty for the other side's process loopback).
    pub device: String,
}

const FORMAT: WAVEFORMATEX = WAVEFORMATEX {
    wFormatTag: WAVE_FORMAT_PCM as u16,
    nChannels: 1,
    nSamplesPerSec: 48_000,
    nAvgBytesPerSec: 96_000,
    nBlockAlign: 2,
    wBitsPerSample: 16,
    cbSize: 0,
};
const CONVERT: u32 = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
// 1 s, in 100 ns: room for a slow moment of the recorder's thread (a long write) without losing audio.
const BUFFER: i64 = 10_000_000;

impl Stream {
    /// The other side, and which way it is taken ("process" or "device").
    pub fn other_side() -> windows::core::Result<(Self, &'static str)> {
        match unsafe { process_loopback() } {
            Ok(client) => Ok((Self::start(client, AUDCLNT_STREAMFLAGS_LOOPBACK)?, "process")),
            Err(error) => {
                log::info!("[record] process loopback: {error}; the output device instead");
                let device = unsafe { enumerator()?.GetDefaultAudioEndpoint(eRender, eConsole)? };
                Ok((Self::open(&device, AUDCLNT_STREAMFLAGS_LOOPBACK)?, "device"))
            }
        }
    }

    /// The microphone picked in Settings (an endpoint id), or the default one: also when the picked one
    /// is not connected now, said in the log as on the Mac. True: the default is in use.
    pub fn microphone(picked: Option<&str>) -> windows::core::Result<(Self, bool)> {
        if let Some(id) = picked {
            match unsafe { device(id) }.and_then(|d| Self::open(&d, 0)) {
                Ok(stream) => return Ok((stream, false)),
                Err(error) => log::warn!("[record] the microphone picked in Settings is not connected ({error}): the system default instead"),
            }
        }
        let device = unsafe { enumerator()?.GetDefaultAudioEndpoint(eCapture, eConsole)? };
        Ok((Self::open(&device, 0)?, true))
    }

    fn open(device: &IMMDevice, flags: u32) -> windows::core::Result<Self> {
        let mut stream = Self::start(unsafe { device.Activate(CLSCTX_ALL, None)? }, flags)?;
        stream.device = unsafe { id(device)? };
        Ok(stream)
    }

    fn start(client: IAudioClient, flags: u32) -> windows::core::Result<Self> {
        unsafe {
            client.Initialize(AUDCLNT_SHAREMODE_SHARED, flags | CONVERT, BUFFER, 0, &FORMAT, None)?;
            let capture: IAudioCaptureClient = client.GetService()?;
            client.Start()?;
            Ok(Stream { client, capture, zeros: Vec::new(), samples: 0, breaks: 0, span: None, silent: 0, peak: 0, next: None, device: String::new() })
        }
    }

    /// Every packet waiting, oldest first: `f(time in 100 ns, samples)`. A silent packet comes as zeros.
    pub fn drain(&mut self, mut f: impl FnMut(i64, &[i16])) -> windows::core::Result<()> {
        unsafe {
            while self.capture.GetNextPacketSize()? > 0 {
                let (mut data, mut frames, mut flags, mut time) = (std::ptr::null_mut(), 0u32, 0u32, 0u64);
                self.capture.GetBuffer(&mut data, &mut frames, &mut flags, None, Some(&mut time as *mut u64))?;
                self.samples += frames as u64;
                self.breaks += (flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY.0 as u32 != 0) as u64;
                // A time Windows says is wrong: the packet goes right after the last one.
                let time = match self.next {
                    Some(next) if flags & AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR.0 as u32 != 0 => next,
                    _ => time as i64,
                };
                self.next = Some(time + typedup_core::timeline::ticks_at(frames as i64));
                self.span = Some(self.span.map_or((time, time), |(first, _)| (first, time)));
                if flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0 || data.is_null() {
                    self.silent += frames as u64;
                    self.zeros.resize(frames as usize, 0);
                    f(time, &self.zeros);
                } else {
                    let samples = std::slice::from_raw_parts(data as *const i16, frames as usize);
                    self.peak = samples.iter().fold(self.peak, |peak, s| peak.max(s.unsigned_abs()));
                    f(time, samples);
                }
                self.capture.ReleaseBuffer(frames)?;
            }
        }
        Ok(())
    }
}

impl std::fmt::Display for Stream {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        let over = self.span.map_or(0.0, |(first, last)| (last - first) as f64 / 1e7);
        write!(
            f,
            "{:.1} s of audio over {over:.1} s, {} gaps reported, {:.1} s marked silent, loudest {:.1} dBFS",
            self.samples as f64 / 48_000.0,
            self.breaks,
            self.silent as f64 / 48_000.0,
            20.0 * (self.peak.max(1) as f64 / 32_768.0).log10()
        )
    }
}

impl Drop for Stream {
    fn drop(&mut self) {
        let _ = unsafe { self.client.Stop() };
    }
}

unsafe fn enumerator() -> windows::core::Result<IMMDeviceEnumerator> {
    CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)
}

/// A connected microphone by its endpoint id.
unsafe fn device(id: &str) -> windows::core::Result<IMMDevice> {
    let device = enumerator()?.GetDevice(&windows::core::HSTRING::from(id))?;
    if device.GetState()? != DEVICE_STATE_ACTIVE {
        return Err(windows::core::Error::new(HRESULT(0x8889_0004u32 as i32), "not connected")); // AUDCLNT_E_DEVICE_INVALIDATED
    }
    Ok(device)
}

unsafe fn id(device: &IMMDevice) -> windows::core::Result<String> {
    let raw = device.GetId()?;
    let id = raw.to_string();
    CoTaskMemFree(Some(raw.0 as *const _));
    id.map_err(|_| windows::core::Error::from(HRESULT(0x8000_4005u32 as i32)))
}

/// The default microphone's endpoint id now, if there is one.
pub fn default_microphone() -> Option<String> {
    unsafe { enumerator().and_then(|e| e.GetDefaultAudioEndpoint(eCapture, eConsole)).and_then(|d| id(&d)).ok() }
}

/// The connected microphones (endpoint id, name as Windows shows it), in Windows' order.
pub fn microphones() -> windows::core::Result<Vec<(String, String)>> {
    unsafe {
        let all = enumerator()?.EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE)?;
        (0..all.GetCount()?)
            .map(|n| {
                let device = all.Item(n)?;
                let name = device.OpenPropertyStore(STGM_READ)?.GetValue(&PKEY_Device_FriendlyName)?.to_string();
                Ok((id(&device)?, name))
            })
            .collect()
    }
}

/// The default device of `flow`, as the log and the diagnostics name it: "Headset (Jabra), 48000 Hz, 2 ch".
pub fn default_device_name(flow: EDataFlow) -> String {
    unsafe {
        CoCreateInstance::<_, IMMDeviceEnumerator>(&MMDeviceEnumerator, None, CLSCTX_ALL)
            .and_then(|e| e.GetDefaultAudioEndpoint(flow, eConsole))
            .map_or_else(|e| format!("none ({e})"), |d| describe(&d))
    }
}

/// Every working device of `flow` (inputs: `eCapture`, outputs: `eRender`), for the diagnostics.
pub fn device_names(flow: EDataFlow) -> Vec<String> {
    let all = unsafe {
        CoCreateInstance::<_, IMMDeviceEnumerator>(&MMDeviceEnumerator, None, CLSCTX_ALL)
            .and_then(|e| e.EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE))
    };
    match all {
        Ok(all) => (0..unsafe { all.GetCount() }.unwrap_or(0))
            .filter_map(|i| unsafe { all.Item(i) }.ok())
            .map(|d| unsafe { describe(&d) })
            .collect(),
        Err(error) => vec![format!("not listed ({error})")],
    }
}

/// Its name and the format Windows mixes it in (what AUTOCONVERTPCM turns into 48 kHz mono).
unsafe fn describe(device: &IMMDevice) -> String {
    let name = device
        .OpenPropertyStore(STGM_READ)
        .and_then(|store| store.GetValue(&PKEY_Device_FriendlyName))
        .ok()
        .and_then(|value| value.Anonymous.Anonymous.Anonymous.pwszVal.to_string().ok())
        .unwrap_or_else(|| "unnamed".into());
    let format = device.Activate::<IAudioClient>(CLSCTX_ALL, None).and_then(|client| client.GetMixFormat()).map(|f| {
        let w = std::ptr::read_unaligned(f); // packed: its fields are copied, not borrowed
        let text = format!("{} Hz, {} ch, {} bit", { w.nSamplesPerSec }, { w.nChannels }, { w.wBitsPerSample });
        CoTaskMemFree(Some(f as *const _));
        text
    });
    format!("{name}, {}", format.unwrap_or_else(|e| format!("format unknown ({e})")))
}

/// Told when Windows has made the loopback client (it answers on a thread of its own: agile).
#[implement(IActivateAudioInterfaceCompletionHandler, IAgileObject)]
struct Activated(mpsc::Sender<()>);

impl IAgileObject_Impl for Activated_Impl {}

impl IActivateAudioInterfaceCompletionHandler_Impl for Activated_Impl {
    fn ActivateCompleted(&self, _: Ref<IActivateAudioInterfaceAsyncOperation>) -> windows::core::Result<()> {
        let _ = self.0.send(());
        Ok(())
    }
}

/// A capture client for everything played except this process and its children.
unsafe fn process_loopback() -> windows::core::Result<IAudioClient> {
    let mut params = AUDIOCLIENT_ACTIVATION_PARAMS {
        ActivationType: AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK,
        Anonymous: AUDIOCLIENT_ACTIVATION_PARAMS_0 {
            ProcessLoopbackParams: AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS {
                TargetProcessId: std::process::id(),
                ProcessLoopbackMode: PROCESS_LOOPBACK_MODE_EXCLUDE_TARGET_PROCESS_TREE,
            },
        },
    };
    // The blob points at `params` on this stack: never cleared — PROPVARIANT's Drop would hand it to
    // CoTaskMemFree, and the heap would kill the process (it did: 0xc0000409).
    let mut prop = std::mem::ManuallyDrop::new(PROPVARIANT::default());
    (*prop.Anonymous.Anonymous).vt = VT_BLOB;
    (*prop.Anonymous.Anonymous).Anonymous.blob = BLOB {
        cbSize: std::mem::size_of::<AUDIOCLIENT_ACTIVATION_PARAMS>() as u32,
        pBlobData: &mut params as *mut _ as *mut u8,
    };
    let (done, finished) = mpsc::channel();
    let handler: IActivateAudioInterfaceCompletionHandler = Activated(done).into();
    let operation =
        ActivateAudioInterfaceAsync(VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK, &IAudioClient::IID, Some(&*prop as *const _), &handler)?;
    finished
        .recv_timeout(Duration::from_secs(1)) // it answers in milliseconds; the microphone's buffer holds 1 s
        .map_err(|_| windows::core::Error::new(HRESULT(0x8000_000Au32 as i32), "process loopback: no answer"))?;
    let (mut result, mut client) = (HRESULT(0), None);
    operation.GetActivateResult(&mut result, &mut client)?;
    result.ok()?;
    client.ok_or_else(|| windows::core::Error::from(HRESULT(0x8000_4005u32 as i32)))?.cast()
}

/// Now, on the clock of the packets' timestamps (QPC, in 100 ns).
pub fn now() -> i64 {
    use windows::Win32::System::Performance::{QueryPerformanceCounter, QueryPerformanceFrequency};
    let (mut count, mut frequency) = (0i64, 0i64);
    unsafe {
        let _ = QueryPerformanceCounter(&mut count);
        let _ = QueryPerformanceFrequency(&mut frequency);
    }
    (count as i128 * 10_000_000 / frequency.max(1) as i128) as i64
}
