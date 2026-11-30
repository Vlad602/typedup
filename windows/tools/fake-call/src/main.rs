//! Stands in for a call app in the test machine: holds the default microphone and speakers open — an
//! active capture and render session, as a call has — for the given seconds, playing a quiet 440 Hz
//! tone as "the other side" and dropping what it hears. Copied as slack.exe it is "Slack in a call" to
//! Typed Up's detector, and the tone is what its recording should hold:
//!
//!   copy fake-call.exe slack.exe; .\slack.exe 40
//!
//! (PRD/plans/windows.md, «Проверка»: the "fake call"; later it also plays the other side's phrases.)

use std::time::{Duration, Instant};

use windows::Win32::Media::Audio::{
    eCapture, eConsole, eRender, IAudioCaptureClient, IAudioClient, IAudioRenderClient, IMMDeviceEnumerator,
    MMDeviceEnumerator, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM,
    AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, WAVEFORMATEX, WAVE_FORMAT_PCM,
};

/// 48 kHz mono 16-bit; Windows converts to the devices' own format.
const FORMAT: WAVEFORMATEX = WAVEFORMATEX {
    wFormatTag: WAVE_FORMAT_PCM as u16,
    nChannels: 1,
    nSamplesPerSec: 48_000,
    nAvgBytesPerSec: 96_000,
    nBlockAlign: 2,
    wBitsPerSample: 16,
    cbSize: 0,
};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_ALL, COINIT_MULTITHREADED};

fn main() -> windows::core::Result<()> {
    let seconds: u64 = std::env::args().nth(1).and_then(|s| s.parse().ok()).unwrap_or(30);
    unsafe {
        CoInitializeEx(None, COINIT_MULTITHREADED).ok()?;
        let enumerator: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
        let open = |flow| -> windows::core::Result<IAudioClient> {
            let client: IAudioClient = enumerator.GetDefaultAudioEndpoint(flow, eConsole)?.Activate(CLSCTX_ALL, None)?;
            let convert = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
            client.Initialize(AUDCLNT_SHAREMODE_SHARED, convert, 2_000_000, 0, &FORMAT, None)?; // 200 ms
            Ok(client)
        };
        let speakers = open(eRender)?;
        let microphone = open(eCapture)?;
        let render: IAudioRenderClient = speakers.GetService()?;
        let capture: IAudioCaptureClient = microphone.GetService()?;
        let size = speakers.GetBufferSize()?;
        speakers.Start()?;
        microphone.Start()?;
        println!("in a call for {seconds} s (speaker buffer {} ms)", size / 48);
        let until = Instant::now() + Duration::from_secs(seconds);
        let mut phase = 0u64;
        while Instant::now() < until {
            let room = size - speakers.GetCurrentPadding()?;
            if room > 0 {
                let out = std::slice::from_raw_parts_mut(render.GetBuffer(room)? as *mut i16, room as usize);
                for sample in out {
                    *sample = ((phase as f64 * 440.0 * std::f64::consts::TAU / 48_000.0).sin() * 6_000.0) as i16;
                    phase += 1;
                }
                render.ReleaseBuffer(room, 0)?;
            }
            while capture.GetNextPacketSize()? > 0 {
                let (mut data, mut frames, mut flags) = (std::ptr::null_mut(), 0, 0);
                capture.GetBuffer(&mut data, &mut frames, &mut flags, None, None)?;
                capture.ReleaseBuffer(frames)?;
            }
            // Well inside the speakers' buffer: a call app never lets it run dry.
            std::thread::sleep(Duration::from_millis(5));
        }
        speakers.Stop()?;
        microphone.Stop()?;
        println!("hung up");
    }
    Ok(())
}
