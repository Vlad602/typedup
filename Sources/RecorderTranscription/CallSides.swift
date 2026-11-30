import Foundation
import RecorderAudio

/// Which side of a call is audible when — read from the separate tracks of a 3-track recording
/// (`RecordingWriter`: 2 mic, 3 system audio) instead of guessed from the mixed voice.
///
/// Why: in one mono mix the remote voice always comes twice — from the system audio and, ~50–110 ms
/// later, through the room into the mic — and the voice model cannot pull the two sides apart. In 4
/// of 37 calls (2026-10-23…11-04) where both sides talked, the transcript had one "Speaker 1" for
/// everything. The tracks know the side for certain: system audio is the far end, the mic is the room.
///
/// The raw mic still hears the far end, so it first goes through the same echo canceller the
/// recording uses (`CallMixer`). Measured on 8 calls: while the far end talks, the cleaned mic sits
/// at its noise floor (−90…−80 dBFS) where the raw mic carries the echo at −50…−40.
///
/// Each side is then transcribed on its own track (`Transcriber`), so the side of every word is
/// known by construction — and nothing is lost when both talk at once. Whisper on the mix had
/// dropped the far end outright: on 2026-11-04 13.00 four of its five phrases were missing.
///
/// The side is all the tracks tell. Several people may share a side — a meeting room on the mic, a
/// group on the call — so voices within a side are still told apart by diarization, run on that
/// side's track alone (decision #33: the mic is not one person).
struct CallSides {
    enum Side: String { case room, call }

    static let frameSeconds = 0.01
    static let sampleRate = 48_000
    private static let frameLength = sampleRate / 100

    /// Mean square per 10 ms frame: the cleaned mic and the system audio.
    let micPower: [Float]
    let systemPower: [Float]
    /// Above these a frame counts as speech; nil = no speech on that track at all.
    let micThreshold: Float?
    let systemThreshold: Float?

    /// Reads tracks 2 and 3, cancels the echo in the mic, and returns the frame levels plus both
    /// signals at 16 kHz for diarization (~230 MB each per hour; the caller drops them when done).
    static func analyze(_ url: URL) async throws -> (sides: CallSides, mic16k: [Float], system16k: [Float]) {
        guard let micResampler = StreamResampler(from: sampleRate, to: 16_000),
              let systemResampler = StreamResampler(from: sampleRate, to: 16_000) else {
            throw TrackReader.ReadError.cannotRead("no 48→16 kHz converter")
        }
        var micPower: [Float] = [], systemPower: [Float] = []
        var micSum: Float = 0, systemSum: Float = 0, inFrame = 0
        let mixer = CallMixer(sampleRate: sampleRate, echoCancellation: true) { _, _, clean, system, n in
            for j in 0..<n {
                micSum += clean[j] * clean[j]
                systemSum += system[j] * system[j]
                inFrame += 1
                if inFrame == frameLength {
                    micPower.append(micSum / Float(frameLength))
                    systemPower.append(systemSum / Float(frameLength))
                    micSum = 0; systemSum = 0; inFrame = 0
                }
            }
            micResampler.append(clean, n)
            systemResampler.append(system, n)
        }
        try await TrackReader.streamPair(url, 1, 2, sampleRate: sampleRate) { mic, system, n in
            mixer.process(system: system, mic: mic, count: n)
        }
        mixer.finish()
        let sides = CallSides(micPower: micPower, systemPower: systemPower,
                              micThreshold: speechThreshold(micPower),
                              systemThreshold: speechThreshold(systemPower))
        return (sides, micResampler.finish(), systemResampler.finish())
    }

    /// Halfway (in dB) between a track's noise floor and its speech level, or nil when the track
    /// has no speech: less than 20 dB between them, or the loud end is below −65 dBFS. Digital
    /// silence (< −110 dBFS, the system track between talkers) is not the floor.
    static func speechThreshold(_ power: [Float]) -> Float? {
        let db = power.lazy.filter { $0 > 1e-11 }.map { 10 * log10($0) }.sorted()
        guard db.count >= 100 else { return nil }                 // under a second of signal
        let floor = db[db.count / 10]
        let loud = db[min(db.count - 1, db.count * 995 / 1000)]   // speech ≥ 0.5% of the time
        guard loud - floor >= 20, loud > -65 else { return nil }
        return pow(10, (floor + loud) / 2 / 10)
    }

    func threshold(_ side: Side) -> Float? { side == .room ? micThreshold : systemThreshold }

    /// Whether `side` has at least `minimum` seconds of speech within `pad` of [start, end]. Gates
    /// what Whisper wrote for a side: a segment over that side's silence is a hallucination (the
    /// cleaned mic is near-silent between the owner's words). The pad is wide because Whisper's
    /// timestamps can be a second or two off.
    func hasSpeech(_ side: Side, start: Double, end: Double, pad: Double = 1.0, minimum: Double = 0.2) -> Bool {
        guard let t = threshold(side) else { return false }
        let power = side == .room ? micPower : systemPower
        let a = max(0, Int((start - pad) / Self.frameSeconds))
        let b = min(power.count, Int(((end + pad) / Self.frameSeconds).rounded(.up)))
        guard a < b else { return false }
        var frames = 0
        for f in a..<b where power[f] > t { frames += 1 }
        return Double(frames) * Self.frameSeconds >= minimum
    }

    /// Only the stretches where `side` speaks (±0.2 s), back to back — for language detection. The
    /// language probes are 30 s windows; on a side that talks 10% of the time they would land
    /// mostly on silence, and silence answers confidently in any language (2026-11-04 16.32: the
    /// owner's side came out `ru` 1 : `en` 1).
    func speechOnly(_ side: Side, samples16k: [Float]) -> [Float] {
        guard let t = threshold(side) else { return [] }
        let power = side == .room ? micPower : systemPower
        let perFrame = 160, pad = 20   // 16 kHz samples per 10 ms frame; ±0.2 s
        var keep = [Bool](repeating: false, count: power.count)
        for f in power.indices where power[f] > t {
            for g in max(0, f - pad)...min(power.count - 1, f + pad) { keep[g] = true }
        }
        var out: [Float] = []
        out.reserveCapacity(keep.filter { $0 }.count * perFrame)
        for f in keep.indices where keep[f] {
            let a = f * perFrame, b = min(samples16k.count, a + perFrame)
            if a < b { out.append(contentsOf: samples16k[a..<b]) }
        }
        return out
    }

    /// Seconds of speech on each side and of both at once — for the log line.
    var talkSeconds: (room: Double, call: Double, both: Double) {
        var room = 0, call = 0, both = 0
        for f in 0..<min(micPower.count, systemPower.count) {
            let r = micThreshold.map { micPower[f] > $0 } ?? false
            let c = systemThreshold.map { systemPower[f] > $0 } ?? false
            if r { room += 1 }
            if c { call += 1 }
            if r && c { both += 1 }
        }
        return (Double(room) * Self.frameSeconds, Double(call) * Self.frameSeconds, Double(both) * Self.frameSeconds)
    }
}
