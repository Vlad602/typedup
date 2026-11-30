import Foundation
import CWebRTCAPM

/// Turns the two capture streams of a call — system audio (what the speakers play) and the
/// microphone, already on one timeline — into what the recording keeps: the mix, plus both
/// raw signals for the separate tracks.
///
/// The mic hears the speakers, so without help the mix carries every remote word twice:
/// once from the system audio and once, ~100 ms later, through the room. Measured on 37 real
/// calls (2026-11-05): the copy in the mic is only 3–14 dB quieter than the original. Here
/// the mic first goes through WebRTC's echo canceller (AEC3) and noise suppressor, with the
/// system audio as the reference; only the cleaned mic goes into the mix. The raw tracks stay
/// raw, so the echo work can be redone later.
///
/// WebRTC works in 10 ms frames and its output runs `processingDelay` samples behind its
/// input. The raw signals are held back by the same amount, so the cleaned mic, the raw mic
/// and the system audio of one moment always leave together: every output sample `i` is input
/// sample `i`, and the output has exactly as many samples as went in once `finish()` ran.
///
/// One thread only (the mix thread). Everything is allocated up front; no locks, no logging.
public final class CallMixer {
    public typealias Output = (_ mix: UnsafePointer<Float>, _ mic: UnsafePointer<Float>,
                               _ cleanMic: UnsafePointer<Float>, _ system: UnsafePointer<Float>,
                               _ count: Int) -> Void

    /// System audio (remote participants, media) tends to be hot; the mic is quieter.
    public static let systemGain: Float = 0.8
    /// The cleaned mic's gain in the mix when it is not leveled (`micLevel: nil`).
    public static let micGain: Float = 2.5

    /// Automatic level of the owner's voice in the mix: WebRTC's AGC2 (adaptive digital gain and
    /// limiter) on the cleaned mic, then a fixed `mixGain`. Why: with the fixed `micGain` the owner
    /// sat 1–5 dB under the far end and moved 7 dB from call to call (11 calls, 2026-10-23…11-05;
    /// "я какой-то тихий" on the first live call), while the far end moves only 3–4 dB — the call
    /// app levels it already. Measured on the same 11 calls with these values: owner vs far end
    /// −2…+1 dB (median 0), no added delay (cross-correlation lag 0, so `webrtcDelay48k` holds),
    /// 0 clipped samples; noise and leftover echo rise with the voice, the ratio stays.
    public struct MicLevel: Sendable {
        /// How far under full scale AGC2 keeps the speech peaks.
        public var headroomDB: Float = 5
        public var maxGainDB: Float = 30
        /// Where the gain starts: about where it settles on a laptop mic (+15 dB on those calls),
        /// so the first words are not quiet (from 0 dB they came out 5–9 dB under).
        public var initialGainDB: Float = 15
        /// Slower than WebRTC's default 6: a recording does not need to react fast.
        public var maxChangeDBPerSecond: Float = 3
        /// The gain never lifts the noise above this.
        public var maxNoiseDBFS: Float = -50
        /// After the level, in the mix: brings the owner to the far end's level (~−25 dBFS).
        public var mixGain: Float = 0.63
        public init() {}
        public static let standard = MicLevel()
    }

    /// How far WebRTC's cleaned mic runs behind its input at 48 kHz with echo cancellation and
    /// noise suppression: band split 36 + AEC3 384 + noise suppressor 288 samples (≈ 14.75 ms).
    /// Measured on real calls by cross-correlation (AEC alone 420, NS alone 324); fixed by the
    /// algorithm, not by the audio. Re-measure if the library or its settings change.
    static let webrtcDelay48k = 708

    /// Whether the mic is really being cleaned (false if switched off or WebRTC failed to start).
    public let echoCancellation: Bool
    /// Samples the output runs behind the input.
    public let processingDelay: Int

    private let apm: OpaquePointer?
    private let frame: Int
    private let output: Output

    // The 10 ms frame being filled, and WebRTC's cleaned frame.
    private let systemFrame: UnsafeMutablePointer<Float>
    private let micFrame: UnsafeMutablePointer<Float>
    private let cleanFrame: UnsafeMutablePointer<Float>
    private var filled = 0

    // Raw samples waiting for their cleaned mic (FIFO).
    private let pendingSystem: UnsafeMutablePointer<Float>
    private let pendingMic: UnsafeMutablePointer<Float>
    private let pendingCapacity: Int
    private var pendingHead = 0
    private var pendingCount = 0
    /// Cleaned samples still to throw away: the first `processingDelay` belong to no input.
    private var skip: Int

    private let outMix: UnsafeMutablePointer<Float>
    private let outMic: UnsafeMutablePointer<Float>
    private let outClean: UnsafeMutablePointer<Float>
    private let outSystem: UnsafeMutablePointer<Float>

    private var frames = 0
    private var failedFrames = 0
    private var clippedSamples = 0
    // WebRTC's own view, sampled about every `statsInterval` frames, at the first frame where
    // the far end is audible (its numbers are instantaneous; read once at the end they would
    // describe the closing silence).
    private let statsInterval = 1000   // 10 s
    private var statsDue = false
    private var statChecks = 0
    /// Delay estimates of the first two hours (720 checks), kept for the median: the first
    /// checks come before the canceller has found the echo, so min/max alone mislead.
    private let delays: UnsafeMutablePointer<Int32>
    private let delaysCapacity = 720
    private var delayCount = 0
    private var erleSum = 0.0, erleCount = 0

    /// Whether the cleaned mic is leveled before mixing (false without echo cancellation).
    public let micLeveled: Bool
    private let micGainInUse: Float

    /// `echoCancellation: false` mixes the raw mic, as before (kept for diagnosis and A/B).
    /// `micLevel`: level the owner's voice for the mix people listen to. The transcription passes
    /// nil: its speech thresholds and diarization were tuned on the unleveled cleaned mic.
    public init(sampleRate: Int, echoCancellation: Bool, micLevel: MicLevel? = nil, output: @escaping Output) {
        frame = sampleRate / 100
        self.output = output
        var apm: OpaquePointer?
        // The processing delay is known for 48 kHz only; anything else mixes the raw mic.
        if echoCancellation && sampleRate == 48_000 {
            if let m = micLevel {
                var level = RecorderAPMLevel(
                    enabled: 1, headroom_db: m.headroomDB, max_gain_db: m.maxGainDB,
                    initial_gain_db: m.initialGainDB, max_gain_change_db_per_second: m.maxChangeDBPerSecond,
                    max_output_noise_level_dbfs: m.maxNoiseDBFS)
                apm = recorder_apm_create(Int32(sampleRate), 1, RecorderAPMNoiseHigh, &level)
            } else {
                apm = recorder_apm_create(Int32(sampleRate), 1, RecorderAPMNoiseHigh, nil)
            }
        }
        self.apm = apm
        micLeveled = micLevel != nil && apm != nil
        micGainInUse = micLeveled ? micLevel!.mixGain : Self.micGain
        self.echoCancellation = apm != nil
        processingDelay = apm != nil ? Self.webrtcDelay48k : 0
        skip = processingDelay

        func buffer(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        systemFrame = buffer(frame)
        micFrame = buffer(frame)
        cleanFrame = buffer(frame)
        // At most `processingDelay` + one frame wait at any time; one more frame of slack.
        pendingCapacity = processingDelay + 2 * frame
        pendingSystem = buffer(pendingCapacity)
        pendingMic = buffer(pendingCapacity)
        outMix = buffer(frame)
        outMic = buffer(frame)
        outClean = buffer(frame)
        outSystem = buffer(frame)
        delays = .allocate(capacity: delaysCapacity)
    }

    deinit {
        if let apm { recorder_apm_destroy(apm) }
        for p in [systemFrame, micFrame, cleanFrame, pendingSystem, pendingMic,
                  outMix, outMic, outClean, outSystem] { p.deallocate() }
        delays.deallocate()
    }

    /// `count` samples of each signal, the same moment of the call.
    public func process(system: UnsafePointer<Float>, mic: UnsafePointer<Float>, count: Int) {
        var i = 0
        while i < count {
            let k = min(frame - filled, count - i)
            (systemFrame + filled).update(from: system + i, count: k)
            (micFrame + filled).update(from: mic + i, count: k)
            enqueue(system + i, mic + i, k)
            filled += k
            i += k
            if filled == frame {
                runFrame()
                filled = 0
            }
        }
    }

    /// End of the recording: pushes silence through until every sample that came in has left.
    public func finish() {
        while pendingCount > 0 {
            for j in filled..<frame { systemFrame[j] = 0; micFrame[j] = 0 }
            filled = 0
            runFrame()
        }
        filled = 0
    }

    /// One line for the log when the recording stops. Counts and WebRTC's own estimates only.
    public var summary: String {
        guard apm != nil else { return "off" }
        var delay = "—"
        if delayCount > 0 {
            let sorted = UnsafeBufferPointer(start: delays, count: delayCount).sorted()
            delay = "\(sorted[sorted.count / 2]) ms median (\(sorted[0])–\(sorted[sorted.count - 1]))"
        }
        let erle = erleCount > 0 ? String(format: "%.0f dB", erleSum / Double(erleCount)) : "—"
        return "on (AEC3 + noise suppression\(micLeveled ? " + mic level" : "")), echo delay \(delay), echo removed \(erle) "
            + "(\(statChecks) checks), frames \(frames), failed \(failedFrames), clipped \(clippedSamples) samples"
    }

    private func enqueue(_ system: UnsafePointer<Float>, _ mic: UnsafePointer<Float>, _ k: Int) {
        var tail = (pendingHead + pendingCount) % pendingCapacity
        for j in 0..<k {
            pendingSystem[tail] = system[j]
            pendingMic[tail] = mic[j]
            tail += 1
            if tail == pendingCapacity { tail = 0 }
        }
        pendingCount += k
    }

    private func runFrame() {
        frames += 1
        if let apm {
            if recorder_apm_render(apm, systemFrame) != 0 || recorder_apm_capture(apm, micFrame, cleanFrame) != 0 {
                // Keep the owner's voice rather than drop it; never happens with a valid setup.
                failedFrames += 1
                cleanFrame.update(from: micFrame, count: frame)
            }
            if frames % statsInterval == 0 { statsDue = true }
            if statsDue { sampleStats(apm) }
        } else {
            cleanFrame.update(from: micFrame, count: frame)
        }
        let start = min(skip, frame)
        skip -= start
        emit(cleanFrame + start, frame - start)
    }

    private func sampleStats(_ apm: OpaquePointer) {
        var energy: Float = 0
        for j in 0..<frame { energy += systemFrame[j] * systemFrame[j] }
        guard energy / Float(frame) > 1e-6 else { return }   // far end silent (below -60 dBFS)
        statsDue = false
        let s = recorder_apm_stats(apm)
        statChecks += 1
        if s.delay_ms >= 0 && delayCount < delaysCapacity {
            delays[delayCount] = s.delay_ms
            delayCount += 1
        }
        if s.erle_db >= 0 { erleSum += s.erle_db; erleCount += 1 }
    }

    /// Pairs `m` cleaned samples with the oldest raw ones and hands the mix out.
    private func emit(_ clean: UnsafePointer<Float>, _ m: Int) {
        let take = min(m, pendingCount)   // fewer only while `finish` flushes
        guard take > 0 else { return }
        var h = pendingHead
        for j in 0..<take {
            let s = pendingSystem[h], c = clean[j]
            outSystem[j] = s
            outMic[j] = pendingMic[h]
            outClean[j] = c
            var v = s * Self.systemGain + c * micGainInUse
            if v > 1 { v = 1; clippedSamples += 1 } else if v < -1 { v = -1; clippedSamples += 1 }
            outMix[j] = v
            h += 1
            if h == pendingCapacity { h = 0 }
        }
        pendingHead = h
        pendingCount -= take
        output(outMix, outMic, outClean, outSystem, take)
    }
}
