import Foundation
import AVFoundation
import CoreAudio
import Accelerate

/// May this app record the sound the Mac plays — the other people on a call? macOS keeps it behind
/// "System Audio Recording Only", and no call says how that stands. So the app finds out the way a
/// recording would: it plays a tone nobody can hear (`Tone`) into a tap on itself that also mutes
/// it, and listens for it. Heard — allowed.
///
/// Getting an app's first tap going waits for macOS's question — "… would like access to record
/// your system audio" — to be answered, and the question closes itself after a minute. So `run`
/// blocks that long at most: never on the main thread. Nothing is kept.
enum SystemAudioCheck {
    struct Result: Sendable {
        enum Verdict: String, Sendable {
            /// The tone came back.
            case allowed
            /// The tone played and the tap gave none of it: macOS keeps the Mac's sound from this app.
            case refused
            /// macOS's question was up the whole minute and nobody answered it: it asks again next time.
            case unanswered
            /// The check itself did not run — no output device, say. Nothing learned.
            case failed
        }
        let verdict: Verdict
        var allowed: Bool { verdict == .allowed }
        /// From making the tap to its sound running: a second or more means macOS's question was on
        /// the screen. Which call it holds up is macOS's business — on 27.2 it was `AudioDeviceStart`
        /// (2026-11-14: the tap and its device were made at once, the start came back with the answer).
        let waited: TimeInterval
        /// What went on, for the log.
        let detail: String
    }

    static func run() -> Result {
        let started = Date()
        var asked: Date?              // the tap is being made: from here macOS may be asking
        var waited: TimeInterval?     // …until its sound runs
        var steps: [String] = []
        func result(_ verdict: Result.Verdict, _ detail: String) -> Result {
            // Failed on the way: what was waited until then.
            let waited = waited ?? asked.map { Date().timeIntervalSince($0) } ?? 0
            let timings = steps.isEmpty ? "" : " (" + steps.joined(separator: ", ") + ")"
            // A minute of waiting and no sound: the question closed itself, whatever came after.
            return Result(verdict: verdict != .allowed && waited >= 55 ? .unanswered : verdict, waited: waited,
                          detail: detail + timings + String(format: ", %.1f s in all", Date().timeIntervalSince(started)))
        }
        /// One call to Core Audio, with how long it took noted for the log.
        func timed(_ name: String, _ call: () -> OSStatus) -> OSStatus {
            let from = Date()
            let status = call()
            steps.append(String(format: "%@ %.1f s", name, Date().timeIntervalSince(from)))
            return status
        }

        // 1. This app's own sound: silence until the tap is there, then the tone.
        let tone = Tone()
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let source = AVAudioSourceNode(format: format) { _, _, frames, buffers in
            tone.render(UnsafeMutableAudioBufferListPointer(buffers), Int(frames))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch { return result(.failed, "no sound out of this app: \(error)") }
        defer { engine.stop() }

        // Playing makes this process an audio client; its object may take a moment to appear.
        var own: AudioObjectID?
        for _ in 0..<20 {
            own = CoreAudioCapture.processObject(pid: getpid())
            if own != nil { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard let own else { return result(.failed, "this app has no audio object") }

        // 2. A tap on this app alone that keeps its sound from the speakers. Waits for the answer.
        let description = CATapDescription(stereoMixdownOfProcesses: [own])
        description.name = "\(AppInfo.name): permission check"
        description.isPrivate = true
        description.muteBehavior = .muted
        asked = Date()
        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = timed("tap") { AudioHardwareCreateProcessTap(description, &tap) }
        guard status == noErr else { return result(.failed, "the tap was not made: status \(status)") }
        defer { AudioHardwareDestroyProcessTap(tap) }

        // 3. Read it the way a recording does (`CoreAudioCapture`), measuring only.
        var composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "\(AppInfo.name) permission check",
            kAudioAggregateDeviceUIDKey: "\(Bundle.main.bundleIdentifier ?? "app").permission-check.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        if let output = CoreAudioCapture.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice),
           let uid = CoreAudioCapture.string(output, kAudioDevicePropertyDeviceUID) {
            composition[kAudioAggregateDeviceClockDeviceKey] = uid
        }
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        status = timed("device") { AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate) }
        guard status == noErr else { return result(.failed, "the aggregate device was not made: status \(status)") }
        defer { AudioHardwareDestroyAggregateDevice(aggregate) }

        let meter = Meter()
        let queue = DispatchQueue(label: "app.typedup.permission-check")
        var proc: AudioDeviceIOProcID?
        status = timed("IO") {
            AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, queue) { _, input, _, _, _ in meter.add(input) }
        }
        guard status == noErr, let proc else { return result(.failed, "no IO: status \(status)") }
        defer { AudioDeviceDestroyIOProcID(aggregate, proc) }
        status = timed("start") { AudioDeviceStart(aggregate, proc) }
        waited = asked.map { Date().timeIntervalSince($0) }
        guard status == noErr else { return result(.failed, "the IO did not start: status \(status)") }
        defer { AudioDeviceStop(aggregate, proc) }

        // 4. The tone, and up to 3 s to hear it (it took 0.1 s when it was allowed).
        tone.on()
        for _ in 0..<30 {
            Thread.sleep(forTimeInterval: 0.1)
            if meter.peak > heard { break }
        }
        let peak = meter.peak, frames = meter.frames, played = tone.played
        if peak > heard {
            return result(.allowed, String(format: "the tone came back as %.0f dB (%d frames)", 20 * log10(peak), frames))
        }
        // Nothing of it in the tap. Refused — if the tone did play: with this app's own sound not
        // running (the output device asleep or gone) the tap had nothing to give either way.
        let got = frames == 0 ? "the tap gave nothing (0 frames)"
            : (peak > 0 ? String(format: "the tap gave %.0f dB (%d frames)", 20 * log10(peak), frames) : "the tap gave exact zeros (\(frames) frames)")
        return result(played > 0 ? .refused : .failed, "\(got), the tone played \(played) frames")
    }

    /// Above this it is the tone: a tap that may not listen gives exact zeros, or nothing.
    private static let heard: Float = 0.000_05   // −86 dB; the tone is −50 dB

    /// A 25 Hz tone at −50 dB, once switched on — the render thread reads, the check switches.
    /// Below what an ear or a laptop's speakers make out at that level: should the tap not mute it
    /// (nobody has seen what a refused tap does to its `muteBehavior`), there is still nothing to hear.
    private final class Tone: @unchecked Sendable {
        private let lock = NSLock()
        private var playing = false
        private var frames = 0
        private var phase: Float = 0
        func on() { lock.lock(); playing = true; lock.unlock() }
        /// Frames of the tone handed to the output so far: zero means this app's sound is not running.
        var played: Int { lock.lock(); defer { lock.unlock() }; return frames }
        func render(_ buffers: UnsafeMutableAudioBufferListPointer, _ frames: Int) {
            lock.lock()
            let playing = self.playing
            if playing { self.frames += frames }
            lock.unlock()
            let step = 2 * Float.pi * 25 / 48_000
            for buffer in buffers {
                guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                var p = phase
                for i in 0..<frames {
                    samples[i] = playing ? 0.003 * sin(p) : 0
                    p += step
                    if p > 2 * Float.pi { p -= 2 * Float.pi }
                }
            }
            phase = (phase + step * Float(frames)).truncatingRemainder(dividingBy: 2 * Float.pi)
        }
    }

    /// The loudest sample and the frames seen, from the IO block.
    private final class Meter: @unchecked Sendable {
        private let lock = NSLock()
        private var loudest: Float = 0
        private var count = 0
        func add(_ input: UnsafePointer<AudioBufferList>) {
            var top: Float = 0, n = 0
            for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
                guard let data = buffer.mData else { continue }
                let samples = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                var m: Float = 0
                vDSP_maxmgv(data.assumingMemoryBound(to: Float.self), 1, &m, vDSP_Length(samples))
                top = max(top, m)
                n += samples / max(Int(buffer.mNumberChannels), 1)
            }
            lock.lock(); loudest = max(loudest, top); count += n; lock.unlock()
        }
        var peak: Float { lock.lock(); defer { lock.unlock() }; return loudest }
        var frames: Int { lock.lock(); defer { lock.unlock() }; return count }
    }
}
