import Foundation
import AVFoundation
import CoreMedia
import RecorderAudio

/// Which of a call's two streams a captured buffer belongs to.
enum CallStream { case system, microphone }

/// Where a capture hands its buffers: `CallRecorder`. System buffers arrive on one serial queue,
/// mic buffers on another.
protocol CaptureSink: AnyObject {
    /// `startTime`: host time of the buffer's first sample, in seconds — the clock of
    /// `CMClockGetHostTimeClock`, the same for both streams; not finite when unknown.
    func captured(_ buffer: AVAudioPCMBuffer, startTime: Double, from stream: CallStream)
    /// The capture stopped by itself; it comes back only through `restart()`.
    func captureFailed(_ reason: String)
}

/// One way of capturing a call's two streams (`CallRecorder.Engine`).
protocol CallCapture: AnyObject {
    func start(_ sink: CaptureSink) throws
    /// After `captureFailed`: capture again, into the same sink.
    func restart() throws
    func stop()
    /// The loudest system-audio sample so far, where the capture can tell whether it was allowed to
    /// listen (a tap that may not gives exact zeros); nil where it cannot.
    var systemPeak: Float? { get }
}

/// Records the meeting: system audio (remote participants, everything you hear) as the primary
/// timeline, with the microphone (your voice) overlaid after echo cancellation (`CallMixer`).
/// Where the two streams come from is the `Engine`: Core Audio taps (`CoreAudioCapture`, the
/// "System Audio Recording Only" permission) or ScreenCaptureKit (`ScreenCaptureKitCapture`, the
/// "Screen & System Audio Recording" permission). Everything after the capture is the same.
final class CallRecorder: CaptureSink {
    enum Engine: String {
        case coreAudio = "taps"
        case screenCaptureKit

        /// The engine for the next recording: Core Audio taps. Hidden switch back while they are new
        /// (`PRD/plans/tap-recording.md`): `defaults write app.typedup.mac recordingEngine -string
        /// screenCaptureKit` — that one needs screen recording. A dev run's `--self-test-engine
        /// taps|screenCaptureKit` wins.
        static var chosen: Engine {
            let args = CommandLine.arguments
            if let i = args.firstIndex(of: "--self-test-engine"), i + 1 < args.count,
               let engine = Engine(rawValue: args[i + 1]) {
                return engine
            }
            return UserDefaults.standard.string(forKey: "recordingEngine").flatMap(Engine.init(rawValue:))
                ?? .coreAudio
        }
    }

    let engine: Engine
    private let capture: CallCapture
    /// See `CallCapture.systemPeak`: above zero, the Mac's sound was heard — system audio is allowed.
    var systemPeak: Float? { capture.systemPeak }
    private let outputURL: URL
    private let sampleRate: Double = 48_000

    private var writer: RecordingWriter?
    /// Echo cancellation + noise suppression of the mic, then the mix. Mix thread only.
    private var mixer: CallMixer?

    private let systemRing = AudioRingBuffer(capacity: 48_000 * 10)
    private let micRing = AudioRingBuffer(capacity: 48_000 * 10)
    /// Puts each mic buffer where its timestamp says it belongs on the system timeline.
    private let alignment = MicAlignment(sampleRate: 48_000)
    /// How long the mix waits for a late mic buffer before mixing that stretch as silence.
    private let micJitterWindow = 48_000 / 2

    private var mixThread: Thread?
    private var running = false
    private let mixDone = DispatchSemaphore(value: 0)

    // While paused we simply drop incoming audio, so the file stays continuous
    // (paused time is omitted, not recorded as silence).
    private var paused = false
    func setPaused(_ value: Bool) {
        paused = value
        alignment.invalidateAnchor()
    }

    /// Called on the main queue if the capture stops unexpectedly (hardware error,
    /// permission revoked, etc.). Set by AppState before starting capture.
    var onStreamError: (() -> Void)?

    // Hold: while the call is quiet (`MeetingMonitor.onQuiet`) the mix goes to memory instead of
    // the file — written on if the call comes back (`releaseHold`), dropped if it ends (`stop`).
    // So a call that blinks out for a few seconds stays one file without a gap, and a call that
    // really ended leaves no dead tail. The main thread switches the state; the mix thread fills
    // and flushes. Capacity covers the 30 s quiet grace with margin.
    private enum HoldState { case off, holding, flushing }
    private let holdLock = NSLock()
    private var holdState = HoldState.off
    private var held: (mix: AudioRingBuffer, mic: AudioRingBuffer, system: AudioRingBuffer)?
    private let heldCapacity = 48_000 * 45
    private var heldLost = 0
    private var flushBuffers: (mix: UnsafeMutablePointer<Float>, mic: UnsafeMutablePointer<Float>,
                               system: UnsafeMutablePointer<Float>)?
    private let flushChunk = 8192
    private var mixFinished = false
    /// Seconds of held audio that `stop()` dropped (the call had ended). Read after `stop()`.
    private(set) var discardedSeconds: Double = 0

    /// The call went quiet: keep the audio in memory from now on.
    func hold() {
        holdLock.lock(); defer { holdLock.unlock() }
        if held == nil {
            held = (AudioRingBuffer(capacity: heldCapacity), AudioRingBuffer(capacity: heldCapacity),
                    AudioRingBuffer(capacity: heldCapacity))
            flushBuffers = (.allocate(capacity: flushChunk), .allocate(capacity: flushChunk), .allocate(capacity: flushChunk))
        }
        if holdState == .off { heldLost = 0 }
        holdState = .holding
    }

    /// The call came back: write what was held, then carry on. Returns the seconds held.
    @discardableResult
    func releaseHold() -> Double {
        holdLock.lock(); defer { holdLock.unlock() }
        guard holdState == .holding, let held else { return 0 }
        holdState = .flushing
        return Double(held.mix.availableCount + heldLost) / sampleRate
    }

    // Optional tee of the final mixed mono stream (post-gain, paused samples already
    // dropped) to the video recorder's audio track. Set/cleared from the main actor;
    // read on the mix thread (not the realtime IOProc) under a short lock.
    private let tapLock = NSLock()
    private var audioTap: ((UnsafePointer<Float>, Int) -> Void)?
    func setAudioTap(_ tap: ((UnsafePointer<Float>, Int) -> Void)?) {
        tapLock.lock(); audioTap = tap; tapLock.unlock()
    }

    // Common target format. Each stream may arrive at a different rate (the mic
    // is often 24 kHz in a huddle), so we resample both to this before mixing.
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: 48_000, channels: 1, interleaved: false)!
    // Each used on its own stream's queue only.
    private var systemConverter: AVAudioConverter?
    private var micConverter: AVAudioConverter?

    init(outputURL: URL, microphoneDeviceID: String?, engine: Engine = .chosen) {
        self.outputURL = outputURL
        self.engine = engine
        switch engine {
        case .coreAudio: capture = CoreAudioCapture(microphoneDeviceID: microphoneDeviceID)
        case .screenCaptureKit: capture = ScreenCaptureKitCapture(microphoneDeviceID: microphoneDeviceID)
        }
    }

    // MARK: - Lifecycle

    func start() throws {
        let writer = try RecordingWriter(url: outputURL, sampleRate: sampleRate)
        writer.start()
        self.writer = writer
        // Hidden switch for diagnosis: `defaults write app.typedup.mac echoCancellation -bool NO`.
        let echoCancellation = UserDefaults.standard.object(forKey: "echoCancellation") as? Bool ?? true
        // Same for the owner's level in the mix: `defaults write app.typedup.mac micLevel -bool NO`.
        let micLevel = UserDefaults.standard.object(forKey: "micLevel") as? Bool ?? true
        let mixer = CallMixer(sampleRate: Int(sampleRate), echoCancellation: echoCancellation,
                              micLevel: micLevel ? .standard : nil) {
            [writer, unowned self] mix, mic, _, system, n in
            if self.divertToHold(mix, mic, system, n, writer) { return }
            writer.push(mix: mix, mic: mic, system: system, count: n)
            self.tapLock.lock(); let tap = self.audioTap; self.tapLock.unlock()
            tap?(mix, n)
        }
        self.mixer = mixer
        Log.record.notice("echo cancellation: \(mixer.echoCancellation ? "on" : (echoCancellation ? "failed to start, raw mic" : "off by setting"), privacy: .public)")

        try capture.start(self)

        running = true
        let thread = Thread { [weak self] in self?.mixLoop() }
        thread.name = "app.typedup.record.mix"
        thread.qualityOfService = .userInitiated
        mixThread = thread
        thread.start()
    }

    /// Rebuilds ONLY the capture after the system killed it (e.g. macOS's low-disk purge stops
    /// every ScreenCaptureKit stream in the OS; the output device a tap was read through was
    /// unplugged). The writer, ring buffers, mix thread, pause flag and audio tap keep running,
    /// so the recording continues into the same file: timestamps are sample-counted, so the
    /// outage window is simply absent, like a short pause (the mic re-anchors on the first
    /// system buffer after it, see `MicAlignment`).
    func restartCapture() throws {
        alignment.invalidateAnchor()
        try capture.restart()
    }

    func stop() {
        capture.stop()

        if running {
            running = false
            mixFinished = mixDone.wait(timeout: .now() + 5.0) == .success
        }
        settleHold()
        writer?.finish()
        writer = nil
        Log.record.notice("alignment: \(self.alignment.summary, privacy: .public)")
        if let mixer { Log.record.notice("echo cancellation: \(mixer.summary, privacy: .public)") }
        mixer = nil
    }

    // MARK: - CaptureSink

    func captured(_ input: AVAudioPCMBuffer, startTime start: Double, from stream: CallStream) {
        guard !paused, input.frameLength > 0 else { return }

        let converter: AVAudioConverter?
        if stream == .system {
            if systemConverter?.inputFormat != input.format {
                systemConverter = AVAudioConverter(from: input.format, to: outputFormat)
            }
            converter = systemConverter
        } else {
            if micConverter?.inputFormat != input.format {
                micConverter = AVAudioConverter(from: input.format, to: outputFormat)
            }
            converter = micConverter
        }
        guard let converter else { return }

        let ratio = outputFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }

        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return input
        }
        guard error == nil, output.frameLength > 0, let channel = output.floatChannelData else { return }

        let n = Int(output.frameLength)
        let samples = channel[0]
        if stream == .system {
            let stored = systemRing.write(samples, n)
            alignment.systemWrote(count: stored,
                                  endTime: start + Double(input.frameLength) / input.format.sampleRate)
        } else {
            let place = alignment.placeMic(startTime: start, count: n)
            if place.fill > 0 { micRing.writeSilence(place.fill) }
            if place.drop < n { micRing.write(samples + place.drop, n - place.drop) }
        }
    }

    func captureFailed(_ reason: String) {
        Log.record.error("capture stopped: \(reason, privacy: .public)")
        let cb = onStreamError
        DispatchQueue.main.async { cb?() }
    }

    // MARK: - Hold (quiet call)

    /// Mix thread, for every mixed chunk. True when the chunk went into the hold instead of the
    /// file. While flushing, new chunks queue behind the held ones and the queue drains into the
    /// writer as fast as it has room, so nothing overflows and the order is kept.
    private func divertToHold(_ mix: UnsafePointer<Float>, _ mic: UnsafePointer<Float>,
                              _ system: UnsafePointer<Float>, _ n: Int, _ writer: RecordingWriter) -> Bool {
        holdLock.lock(); defer { holdLock.unlock() }
        guard holdState != .off, let held else { return false }
        let stored = held.mix.write(mix, n)
        held.mic.write(mic, n)
        held.system.write(system, n)
        heldLost += n - stored
        if holdState == .flushing { flushHeld(writer) }
        return true
    }

    /// Moves held audio into the writer (and the video's audio) while the writer has room.
    /// Caller holds `holdLock`; runs on the mix thread, or in `stop()` once it has finished.
    private func flushHeld(_ writer: RecordingWriter) {
        guard let held, let buffers = flushBuffers else { return }
        tapLock.lock(); let tap = audioTap; tapLock.unlock()
        while held.mix.availableCount > 0 {
            if writer.freeSpace < flushChunk { break }   // the writer catches up; the rest goes next chunk
            let n = held.mix.read(buffers.mix, flushChunk)
            _ = held.mic.read(buffers.mic, n)
            _ = held.system.read(buffers.system, n)
            writer.push(mix: buffers.mix, mic: buffers.mic, system: buffers.system, count: n)
            tap?(buffers.mix, n)
        }
        if held.mix.availableCount == 0 {
            holdState = .off
            if heldLost > 0 {
                // Never seen: the hold outlasted its capacity. All three tracks lost the same samples.
                Log.record.error("hold overflowed: \(Double(self.heldLost) / self.sampleRate, format: .fixed(precision: 1), privacy: .public)s of audio lost")
            }
        }
    }

    /// At stop, after the mix thread is done: a hold still open means the call ended — drop it;
    /// a flush still under way is finished (nothing else pushes to the writer by then).
    private func settleHold() {
        holdLock.lock(); defer { holdLock.unlock() }
        guard let held else { return }
        switch holdState {
        case .holding:
            discardedSeconds = Double(held.mix.availableCount + heldLost) / sampleRate
        case .flushing:
            if mixFinished, let writer {
                var tries = 0
                while held.mix.availableCount > 0, tries < 2000 {
                    flushHeld(writer)
                    if held.mix.availableCount > 0 { usleep(2_000); tries += 1 }
                }
            }
        case .off:
            break
        }
        holdState = .off
        if let buffers = flushBuffers {
            buffers.mix.deallocate(); buffers.mic.deallocate(); buffers.system.deallocate()
        }
        flushBuffers = nil
        self.held = nil
    }

    // MARK: - Mixing (system audio primary, mic overlaid)

    private func mixLoop() {
        let capacity = 4096
        let systemBuffer = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let micBuffer = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        defer {
            systemBuffer.deallocate()
            micBuffer.deallocate()
            mixDone.signal()
        }
        guard let mixer else { return }

        // System audio is the primary timeline; the mic is overlaid after echo cancellation.
        // The mix, the raw mic and the raw system audio go to the .m4a writer as three tracks
        // of one timeline (see RecordingWriter); the mix alone is teed to the video's audio.
        // CallMixer holds everything back by its processing delay (~15 ms) so all three stay
        // in step; `finish()` lets the last of it out.
        func mixAndWrite(_ n: Int) {
            let m = micRing.read(micBuffer, n)
            // The mic has nothing for this stretch: mix it as silence so every track
            // advances by exactly n samples, and tell the alignment those slots are taken —
            // if the mic was only late, its late samples get dropped instead of shifting it.
            if m < n {
                for i in m..<n { micBuffer[i] = 0 }
                alignment.mixerPadded(n - m)
            }
            mixer.process(system: systemBuffer, mic: micBuffer, count: n)
        }

        while running {
            // Mix what both streams already have. Mic buffers arrive in bursts, often
            // 10–20 ms after the system audio of the same moment, so wait for the mic until
            // the system side is a whole jitter window ahead — only then is that stretch
            // mixed with silence for the mic.
            let s = systemRing.availableCount
            var n = min(s, micRing.availableCount, capacity)
            if s - n > micJitterWindow { n = min(s, capacity) }
            if n == 0 { usleep(4_000); continue }
            mixAndWrite(systemRing.read(systemBuffer, n))
        }
        // Final drain of whatever remains.
        while true {
            let n = systemRing.read(systemBuffer, capacity)
            if n == 0 { break }
            mixAndWrite(n)
        }
        mixer.finish()
    }
}

extension CMSampleBuffer {
    /// The buffer's audio as it came (format, rate and channels untouched), for `CallRecorder`.
    func pcmBuffer() -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(self),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              let format = AVAudioFormat(streamDescription: asbd) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(self))
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        pcm.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            self, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList)
        guard status == noErr else { return nil }
        return pcm
    }
}
