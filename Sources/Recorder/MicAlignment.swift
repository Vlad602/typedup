import Foundation
import Darwin

/// Keeps the microphone on the system-audio timeline by timestamps, not by sample counts.
///
/// The mix used to take whatever mic samples were in the ring each round and pad the rest
/// with silence. A mic buffer that arrived 10–20 ms late was then written *after* that
/// silence, so the mic slipped behind the system audio for good. Measured 2026-11-05 on 37
/// real calls: the echo delay (mic vs system) climbed in steps, e.g. by 146 ms over 49 minutes
/// (5–80 ms a step), while the system track stayed true to wall-clock time. Every step
/// is a new echo path for echo cancellation, and the owner's replies drift later in the mix.
///
/// Now the system stream is the timeline (sample n of the file = system sample n). Each
/// system buffer leaves an anchor — "timeline index i is host time t". Each mic buffer
/// carries its own host-time stamp, so its place on the timeline is known: if the mic is
/// behind that place, silence fills the gap (the mic really lost samples); if it is ahead
/// (late samples the mix already covered with silence), the overlap is dropped. Differences
/// up to `tolerance` are left alone, so timestamp jitter never turns into clicks.
///
/// Called from three threads — the system queue, the mic queue and the mix thread — under
/// one short lock, like `AudioRingBuffer`. No allocation, no logging inside.
final class MicAlignment {
    private let sampleRate: Double
    /// Larger corrections only. 1 ms: above timestamp jitter, below anything audible.
    private let tolerance: Int64
    /// Beyond this the timestamps are not on one clock; alignment switches itself off.
    private let insaneDistance: Int64

    private let lock: UnsafeMutablePointer<os_unfair_lock>
    // Timeline index of the sample after the last system buffer, and its host time.
    private var anchorIndex: Int64 = 0
    private var anchorTime: Double = 0
    private var anchorValid = false
    // Timeline index of the next mic sample (mic writes + silence the mix padded in).
    private var micIndex: Int64 = 0
    private var disabled = false

    // Counters for the end-of-recording log line.
    private var filled = 0, filledSamples: Int64 = 0
    private var dropped = 0, droppedSamples: Int64 = 0
    private var padded = 0, paddedSamples: Int64 = 0
    private var maxUncorrected: Int64 = 0

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        tolerance = Int64(sampleRate / 1000)
        insaneDistance = Int64(sampleRate * 10)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// System queue: `count` samples were stored; the input buffer ended at `endTime`.
    func systemWrote(count: Int, endTime: Double) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        anchorIndex += Int64(count)
        anchorTime = endTime
        anchorValid = endTime.isFinite   // a buffer without a timestamp cannot anchor
    }

    /// Mic queue, before storing a converted buffer of `count` samples that starts at host
    /// time `startTime`. Returns how much silence to write first and how many of the
    /// buffer's leading samples to skip; the caller stores `fill` zeros + `count - drop`.
    /// A buffer without a timestamp (`startTime` not finite) is stored as is, but counted.
    func placeMic(startTime: Double, count: Int) -> (fill: Int, drop: Int) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        // Before the first system buffer there is no timeline yet: mic audio from before
        // it would land at 0:00 and push the real start of the mic later.
        if anchorIndex == 0 && !disabled { return (0, count) }
        var fill = 0, drop = 0
        let offset = (startTime - anchorTime) * sampleRate
        if anchorValid && !disabled && offset.isFinite {
            let d = abs(offset) > Double(insaneDistance) * 2
                ? Int64.max : anchorIndex + Int64(offset.rounded()) - micIndex
            if d == Int64.max || abs(d) > insaneDistance {
                disabled = true
            } else if d > tolerance {
                fill = Int(d)
                filled += 1; filledSamples += d
            } else if d < -tolerance {
                drop = Int(min(-d, Int64(count)))
                dropped += 1; droppedSamples += Int64(drop)
            } else {
                maxUncorrected = max(maxUncorrected, abs(d))
            }
        }
        micIndex += Int64(fill + count - drop)
        return (fill, drop)
    }

    /// Mix thread: the mic ring ran short and `count` mic slots were mixed as silence.
    func mixerPadded(_ count: Int) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        micIndex += Int64(count)
        padded += 1; paddedSamples += Int64(count)
    }

    /// Pause and capture restart: host time jumps while the timeline does not. The next
    /// system buffer sets a fresh anchor; until then mic buffers are stored uncorrected.
    func invalidateAnchor() {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        anchorValid = false
    }

    /// One line for the log when the recording stops. Ours to log publicly: counts only.
    var summary: String {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        let rate = sampleRate
        let ms = { (s: Int64) in String(format: "%.0f ms", Double(s) / rate * 1000) }
        return "mic gaps filled \(filled) (\(ms(filledSamples))), late mic dropped \(dropped) (\(ms(droppedSamples))), "
            + "mixed as silence \(padded) (\(ms(paddedSamples))), max uncorrected \(maxUncorrected) samples"
            + (disabled ? ", OFF: timestamps not on one clock" : "")
    }
}
