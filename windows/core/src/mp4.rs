//! How long a recording is, from its `.m4a` itself: the movie header (`moov` → `mvhd`) holds the
//! length and its time scale. Only box headers are read — the sound (`mdat`) is skipped over — so the
//! list of recordings stays quick. A file still being written has no `moov` yet (Media Foundation
//! writes it at the end): it has no length.

use std::io::{Read, Seek, SeekFrom, Write};

/// The length in seconds; `None` when the file has no finished movie header.
pub fn seconds(file: &mut (impl Read + Seek)) -> Option<f64> {
    let end = file.seek(SeekFrom::End(0)).ok()?;
    let moov = find(file, 0, end, b"moov")?;
    let mvhd = find(file, moov.0, moov.1, b"mvhd")?;
    file.seek(SeekFrom::Start(mvhd.0)).ok()?;
    let version = read::<1>(file)?[0];
    // Version 0 has 32-bit times, 1 has 64-bit ones; no other exists. A header too short for its
    // version would read on into the next box.
    let (scale, length) = match version {
        0 if mvhd.1 - mvhd.0 >= 20 => {
            file.seek(SeekFrom::Current(3 + 8)).ok()?; // flags, creation and change times
            let (scale, length) = (u32::from_be_bytes(read(file)?), u32::from_be_bytes(read(file)?));
            (scale, (length != u32::MAX).then_some(length as u64)?) // all ones: length unknown
        }
        1 if mvhd.1 - mvhd.0 >= 32 => {
            file.seek(SeekFrom::Current(3 + 16)).ok()?;
            let (scale, length) = (u32::from_be_bytes(read(file)?), u64::from_be_bytes(read(file)?));
            (scale, (length != u64::MAX).then_some(length)?)
        }
        _ => return None,
    };
    (scale > 0).then(|| length as f64 / scale as f64)
}

/// The body (start, end) of the first box of this kind between `start` and `end`.
fn find(file: &mut (impl Read + Seek), mut at: u64, end: u64, kind: &[u8; 4]) -> Option<(u64, u64)> {
    while at + 8 <= end {
        file.seek(SeekFrom::Start(at)).ok()?;
        let header = read::<8>(file)?;
        let mut size = u32::from_be_bytes(header[..4].try_into().unwrap()) as u64;
        let mut body = at + 8;
        if size == 1 {
            size = u64::from_be_bytes(read(file)?); // a 64-bit size follows
            body += 8;
        } else if size == 0 {
            size = end - at; // to the end
        }
        let next = at.checked_add(size).filter(|&n| n <= end && n >= body)?;
        if &header[4..] == kind {
            return Some((body, next));
        }
        at = next;
    }
    None
}

/// One track's header (`moov` → `trak` → `tkhd`), in the order the file holds them.
#[derive(Debug, PartialEq)]
pub struct TrackHeader {
    pub id: u32,
    /// The header's flags (1: enabled, the track a player plays).
    pub flags: u8,
    /// In the movie's time scale.
    pub duration: u64,
    /// Where the flags' last byte and the id are in the file.
    flags_at: u64,
    id_at: u64,
}

/// The tracks' headers, in file order; `None` for a file with no finished movie header.
pub fn tracks(file: &mut (impl Read + Seek)) -> Option<Vec<TrackHeader>> {
    let end = file.seek(SeekFrom::End(0)).ok()?;
    let moov = find(file, 0, end, b"moov")?;
    let (mut out, mut at) = (Vec::new(), moov.0);
    while let Some(trak) = find(file, at, moov.1, b"trak") {
        let tkhd = find(file, trak.0, trak.1, b"tkhd")?;
        file.seek(SeekFrom::Start(tkhd.0)).ok()?;
        let [version, _, _, flags] = read::<4>(file)?;
        let times = if version == 0 { 8 } else { 16 }; // creation and change times
        let (id, duration) = match version {
            0 if tkhd.1 - tkhd.0 >= 24 => {
                file.seek(SeekFrom::Current(8)).ok()?; // creation and change times
                let id = u32::from_be_bytes(read(file)?);
                file.seek(SeekFrom::Current(4)).ok()?;
                (id, u32::from_be_bytes(read(file)?) as u64)
            }
            1 if tkhd.1 - tkhd.0 >= 36 => {
                file.seek(SeekFrom::Current(16)).ok()?;
                let id = u32::from_be_bytes(read(file)?);
                file.seek(SeekFrom::Current(4)).ok()?;
                (id, u64::from_be_bytes(read(file)?))
            }
            _ => return None,
        };
        out.push(TrackHeader { id, flags, duration, flags_at: tkhd.0 + 3, id_at: tkhd.0 + 4 + times });
        at = trak.1;
    }
    Some(out)
}

/// For a file whose last track is the mix (`writer.rs` on Windows): marks it the only track to play and
/// gives it the lowest id, the others in turn — ids in the Mac's order, 1 the mix. Players that go by
/// the flag (QuickTime, ffmpeg, VLC) play the mix; Media Foundation (Windows' own players) lists a
/// file's tracks last first and plays the first it lists, the mix too. The ids are the file's own,
/// only swapped. `None`: no finished movie header.
pub fn mark_last_as_mix(file: &mut (impl Read + Write + Seek)) -> Option<()> {
    let tracks = tracks(file)?;
    let mut ids: Vec<u32> = tracks.iter().map(|t| t.id).collect();
    ids.sort_unstable();
    for (n, track) in tracks.iter().enumerate() {
        let last = n + 1 == tracks.len();
        file.seek(SeekFrom::Start(track.flags_at)).ok()?;
        file.write_all(&[if last { track.flags | 1 } else { track.flags & !1 }]).ok()?;
        file.seek(SeekFrom::Start(track.id_at)).ok()?;
        file.write_all(&ids[tracks.len() - 1 - n].to_be_bytes()).ok()?;
    }
    file.flush().ok()
}

fn read<const N: usize>(file: &mut impl Read) -> Option<[u8; N]> {
    let mut bytes = [0; N];
    file.read_exact(&mut bytes).ok().map(|_| bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn bx(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut out = ((body.len() + 8) as u32).to_be_bytes().to_vec();
        out.extend_from_slice(kind);
        out.extend_from_slice(body);
        out
    }

    fn mvhd_v0(scale: u32, length: u32) -> Vec<u8> {
        let mut body = vec![0; 12]; // version 0, flags, two times
        body.extend_from_slice(&scale.to_be_bytes());
        body.extend_from_slice(&length.to_be_bytes());
        bx(b"mvhd", &body)
    }

    #[test]
    fn the_test_call_is_30_seconds() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../tools/test-call/test-call.m4a");
        let got = seconds(&mut std::fs::File::open(path).unwrap()).unwrap();
        assert!((got - 30.0).abs() < 0.05, "{got}");
    }

    fn trak(id: u32, flags: u8, duration: u32) -> Vec<u8> {
        let mut body = vec![0, 0, 0, flags];
        body.extend_from_slice(&[0; 8]);
        body.extend_from_slice(&id.to_be_bytes());
        body.extend_from_slice(&[0; 4]);
        body.extend_from_slice(&duration.to_be_bytes());
        body.extend_from_slice(&[0; 60]); // the rest of a real tkhd
        bx(b"trak", &bx(b"tkhd", &body))
    }

    #[test]
    fn the_test_calls_tracks_in_file_order() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../tools/test-call/test-call.m4a");
        let got = tracks(&mut std::fs::File::open(path).unwrap()).unwrap();
        assert_eq!(got.iter().map(|t| t.id).collect::<Vec<_>>(), [1, 2, 3]);
    }

    #[test]
    fn the_last_track_marked_as_the_mix() {
        // As Media Foundation writes it: ids from 2, all enabled (flags 1); the system sound first.
        let mut moov = mvhd_v0(1000, 5);
        moov.extend(bx(b"udta", &[0; 4])); // a box between the tracks is stepped over
        for (id, flags, duration) in [(2, 1, 1000), (3, 3, 2000), (4, 0, 3000)] {
            moov.extend(trak(id, flags, duration));
        }
        let mut file = Cursor::new([bx(b"ftyp", b"M4A "), bx(b"mdat", &[7; 10]), bx(b"moov", &moov)].concat());
        mark_last_as_mix(&mut file).unwrap();
        let got = tracks(&mut file).unwrap();
        assert_eq!(got.iter().map(|t| (t.id, t.flags, t.duration)).collect::<Vec<_>>(), [(4, 0, 1000), (3, 2, 2000), (2, 1, 3000)]);
        assert_eq!(seconds(&mut file), Some(0.005), "the rest of the file untouched");
        assert_eq!(tracks(&mut Cursor::new(bx(b"mdat", &[0; 8]))), None);
    }

    #[test]
    fn moov_after_the_sound_as_media_foundation_writes_it() {
        let mut file = bx(b"ftyp", b"M4A ");
        file.extend(bx(b"mdat", &[7; 1000]));
        file.extend(bx(b"moov", &mvhd_v0(1000, 61_500)));
        assert_eq!(seconds(&mut Cursor::new(file)), Some(61.5));
    }

    #[test]
    fn version_1_and_a_64_bit_box() {
        let mut body = vec![1, 0, 0, 0];
        body.extend_from_slice(&[0; 16]);
        body.extend_from_slice(&48_000u32.to_be_bytes());
        body.extend_from_slice(&(48_000u64 * 7200).to_be_bytes());
        let mut file = 1u32.to_be_bytes().to_vec();
        file.extend_from_slice(b"mdat");
        file.extend_from_slice(&(16u64 + 4).to_be_bytes());
        file.extend_from_slice(&[0; 4]);
        file.extend(bx(b"moov", &bx(b"mvhd", &body)));
        assert_eq!(seconds(&mut Cursor::new(file)), Some(7200.0));
    }

    #[test]
    fn still_being_written_or_broken() {
        let mut file = bx(b"ftyp", b"M4A ");
        file.extend(bx(b"mdat", &[7; 100]));
        assert_eq!(seconds(&mut Cursor::new(file.clone())), None); // no moov yet
        file.extend_from_slice(&[0, 0, 0, 200, b'm', b'o', b'o', b'v']); // runs past the end
        assert_eq!(seconds(&mut Cursor::new(file)), None);
        assert_eq!(seconds(&mut Cursor::new(bx(b"moov", &mvhd_v0(0, 5)))), None); // no time scale
        assert_eq!(seconds(&mut Cursor::new(bx(b"moov", &mvhd_v0(1000, u32::MAX)))), None); // length unknown
        let mut v2 = mvhd_v0(1000, 5);
        v2[8] = 2; // no such version
        assert_eq!(seconds(&mut Cursor::new(bx(b"moov", &v2))), None);
        let mut short = bx(b"mvhd", &[0; 12]); // ends before its time scale…
        short.extend(bx(b"trak", &[0, 0, 3, 232, 0, 0, 0, 5])); // …which is not the next box's
        assert_eq!(seconds(&mut Cursor::new(bx(b"moov", &short))), None);
    }
}
