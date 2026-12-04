//! The recording's file: an .m4a with three AAC tracks: the mix, the microphone, the system sound (the
//! Mac's three, invariant 11). Media Foundation's encoder, mono 48 kHz; 96 kbit/s a track, its lowest
//! (the Mac writes 32).
//! The order: Media Foundation lists a file's tracks last first and plays the first it lists, whatever
//! the tracks' flags and ids say (`tests::track_order`, 2026-11-30); the Mac's order on disk made
//! Windows' players play the system sound alone. So the tracks are written in reverse (the system
//! sound, the microphone, the mix), and once the file is finished the mix is marked the only track to
//! play, with the lowest id (`mp4::mark_last_as_mix`): Windows lists the tracks in the Mac's order,
//! and every player plays the mix. Readers that go by position on disk (AVFoundation, ffmpeg) see the
//! reverse; ours finds the mix by its sound (`sides::first_is_mix`), for files of 0.1.0–0.1.1 as well.

use std::path::{Path, PathBuf};

use typedup_core::timeline::ticks_at;
use windows::core::{GUID, HSTRING};
use windows::Win32::Media::MediaFoundation::{
    IMFMediaType, IMFSample, IMFSinkWriter, MFAudioFormat_AAC, MFAudioFormat_PCM, MFCreateMediaType, MFCreateMemoryBuffer,
    MFCreateSample, MFCreateSinkWriterFromURL, MFMediaType_Audio, MF_MT_AUDIO_AVG_BYTES_PER_SECOND, MF_MT_AUDIO_BITS_PER_SAMPLE, MF_MT_AUDIO_BLOCK_ALIGNMENT,
    MF_MT_AUDIO_NUM_CHANNELS, MF_MT_AUDIO_SAMPLES_PER_SECOND, MF_MT_MAJOR_TYPE, MF_MT_SUBTYPE,
};

pub struct Writer {
    sink: IMFSinkWriter,
    /// The sink's streams of the mix, the microphone, the system sound.
    streams: [u32; 3],
    path: PathBuf,
    /// Samples in the file so far (each track has as many).
    written: i64,
}

impl Writer {
    /// Media Foundation must be started on the thread (recorder.rs does, once).
    pub fn create(path: &Path) -> windows::core::Result<Self> {
        unsafe {
            let sink = MFCreateSinkWriterFromURL(&HSTRING::from(path.as_os_str()), None, None)?;
            let mut streams = [0; 3];
            for stream in streams.iter_mut().rev() {
                *stream = sink.AddStream(&audio(&MFAudioFormat_AAC, 12_000)?)?;
                sink.SetInputMediaType(*stream, &audio(&MFAudioFormat_PCM, 96_000)?, None)?;
            }
            sink.BeginWriting()?;
            Ok(Writer { sink, streams, path: path.to_owned(), written: 0 })
        }
    }

    /// One block of the three tracks, all the same length.
    pub fn write(&mut self, tracks: [&[i16]; 3]) -> windows::core::Result<()> {
        let count = tracks[0].len();
        if count == 0 {
            return Ok(());
        }
        for (n, samples) in tracks.into_iter().enumerate() {
            self.put(n, samples, self.written)?;
        }
        self.written += count as i64;
        Ok(())
    }

    /// One track's samples, from sample `at` on.
    fn put(&self, track: usize, samples: &[i16], at: i64) -> windows::core::Result<()> {
        unsafe { self.sink.WriteSample(self.streams[track], &sample(samples, at)?) }
    }

    /// Seconds in the file.
    pub fn seconds(&self) -> f64 {
        self.written as f64 / typedup_core::timeline::RATE as f64
    }

    /// Closes the file (a file never finished does not play).
    pub fn finish(self) -> windows::core::Result<()> {
        unsafe { self.sink.Finalize()? };
        // Not marked: still a whole recording, only Windows' players play the system sound.
        let marked = std::fs::OpenOptions::new().read(true).write(true).open(&self.path).ok();
        if marked.and_then(|mut file| typedup_core::mp4::mark_last_as_mix(&mut file)).is_none() {
            log::warn!("[record] the mix was not marked as the track to play");
        }
        Ok(())
    }
}

/// A block of sound for a sink's track, from sample `at` on.
pub(crate) unsafe fn sample(samples: &[i16], at: i64) -> windows::core::Result<IMFSample> {
    let bytes = (samples.len() * 2) as u32;
    let buffer = MFCreateMemoryBuffer(bytes)?;
    let mut data = std::ptr::null_mut();
    buffer.Lock(&mut data, None, None)?;
    std::ptr::copy_nonoverlapping(samples.as_ptr() as *const u8, data, bytes as usize);
    buffer.Unlock()?;
    buffer.SetCurrentLength(bytes)?;
    let sample = MFCreateSample()?;
    sample.AddBuffer(&buffer)?;
    sample.SetSampleTime(ticks_at(at))?;
    sample.SetSampleDuration(ticks_at(samples.len() as i64))?;
    Ok(sample)
}

/// Mono 16-bit 48 kHz audio of the given kind.
pub(crate) unsafe fn audio(subtype: &GUID, bytes_per_second: u32) -> windows::core::Result<IMFMediaType> {
    let t = MFCreateMediaType()?;
    t.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Audio)?;
    t.SetGUID(&MF_MT_SUBTYPE, subtype)?;
    t.SetUINT32(&MF_MT_AUDIO_SAMPLES_PER_SECOND, 48_000)?;
    t.SetUINT32(&MF_MT_AUDIO_NUM_CHANNELS, 1)?;
    t.SetUINT32(&MF_MT_AUDIO_BITS_PER_SAMPLE, 16)?;
    t.SetUINT32(&MF_MT_AUDIO_AVG_BYTES_PER_SECOND, bytes_per_second)?;
    if *subtype == MFAudioFormat_PCM {
        t.SetUINT32(&MF_MT_AUDIO_BLOCK_ALIGNMENT, 2)?;
    }
    Ok(t)
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::core::Interface;
    use windows::Win32::Media::MediaFoundation::*;
    use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

    /// A file as the recorder writes it, its tracks told apart by length (the mix 3 s, the microphone
    /// 2 s, the system sound 1 s), read back: on disk, and as Media Foundation (Windows' players and
    /// our transcription) lists them and picks the one to play.
    #[test]
    fn track_order() {
        unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED).ok().unwrap();
            MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET).unwrap();
        }
        let path = std::env::temp_dir().join(format!("typedup-tracks-{}.m4a", std::process::id()));
        let second = vec![3000i16; 48_000];
        let mut writer = Writer::create(&path).unwrap();
        writer.write([&second, &second, &second]).unwrap();
        writer.put(0, &second, 48_000).unwrap();
        writer.put(0, &second, 96_000).unwrap();
        writer.put(1, &second, 48_000).unwrap();
        writer.finish().unwrap();

        let disk = typedup_core::mp4::tracks(&mut std::fs::File::open(&path).unwrap()).unwrap();
        eprintln!("on disk: {disk:?}");
        assert_eq!(disk.len(), 3);
        assert!(disk[0].duration < disk[1].duration && disk[1].duration < disk[2].duration, "on disk: the system sound, the microphone, the mix");
        assert_eq!(disk.iter().map(|t| t.flags & 1).collect::<Vec<_>>(), [0, 0, 1], "only the mix enabled");
        assert!(disk[2].id < disk[1].id && disk[1].id < disk[0].id, "ids in the Mac's order");

        let listed: Vec<(bool, f64)> = unsafe {
            let reader = MFCreateSourceReaderFromURL(&HSTRING::from(path.as_os_str()), None).unwrap();
            let mut raw = std::ptr::null_mut();
            reader.GetServiceForStream(MF_SOURCE_READER_MEDIASOURCE.0 as u32, &GUID::zeroed(), &IMFMediaSource::IID, &mut raw).unwrap();
            let pd = IMFMediaSource::from_raw(raw).CreatePresentationDescriptor().unwrap();
            (0..pd.GetStreamDescriptorCount().unwrap())
                .map(|i| {
                    let (mut selected, mut sd) = (windows::core::BOOL(0), None);
                    pd.GetStreamDescriptorByIndex(i, &mut selected, &mut sd).unwrap();
                    let mut n = 0usize;
                    crate::worker::read_stream(&path, i, |s| n += s.len()).unwrap();
                    (selected.as_bool(), (n as f64 / 48_000.0).round())
                })
                .collect()
        };
        eprintln!("Media Foundation (selected, seconds): {listed:?}");
        let _ = std::fs::remove_file(&path);
        assert_eq!(listed, [(true, 3.0), (false, 2.0), (false, 1.0)], "the mix first and the one played, then the microphone, the system sound");
    }
}
