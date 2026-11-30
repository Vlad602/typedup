import Foundation
import AVFoundation
import CoreMedia
import Darwin

enum RecordingWriterError: Error { case setupFailed }

/// Encodes the recording to an AAC `.m4a` on a background thread, as three mono tracks
/// of one timeline:
///
///   1. **mix** — system + mic, what you hear. The only ENABLED track, so every player
///      (AVPlayer, QuickTime, Quick Look) and `AVAudioFile` see exactly the old file.
///   2. **mic** — the microphone alone, raw (no gain).
///   3. **system** — the system audio alone, raw (no gain).
///
/// Tracks 2 and 3 are the input for telling who is speaking and for echo work
/// (PRD/plans/production-readiness.md §0.1.1). **The order is a contract**: readers find
/// the tracks by position. Every push carries the same number of samples for all three,
/// so they share one timeline; the writer counts what lands on each track and reports a
/// mismatch in the log rather than letting the tracks drift apart silently.
///
/// Uses `AVAssetWriter` with `movieFragmentInterval` so the file is written in
/// self-contained fragments: if the process dies abruptly (crash, `kill -9`,
/// power loss) the file on disk is still a valid, playable `.m4a` up to the last
/// flushed fragment — at most one interval is lost. (Plain `AVAudioFile` needs a
/// clean close to write its index, so a killed process would leave it unplayable.)
final class RecordingWriter {
    /// Track positions in the file. Do not reorder — see the type comment.
    enum Track: Int, CaseIterable { case mix = 0, mic = 1, system = 2 }

    private let assetWriter: AVAssetWriter
    private let inputs: [AVAssetWriterInput]
    private let rings: [AudioRingBuffer]
    private let pcm: AVAudioPCMBuffer
    private let drainCapacity: Int
    private let sampleRate: Double
    private var formatDescription: CMAudioFormatDescription?
    /// Samples written per track (drain thread only; read in `finish` after it stopped).
    private var totalFrames: [Int64] = [0, 0, 0]
    /// Samples a full ring had to drop, per track (mix thread only; read in `finish`
    /// after the mix thread stopped). Three scalars, not an array: no allocation on push.
    private var droppedMix = 0, droppedMic = 0, droppedSystem = 0

    private var thread: Thread?
    private var running = false
    private let finished = DispatchSemaphore(value: 0)

    init(url: URL, sampleRate: Double) throws {
        self.sampleRate = sampleRate
        try? FileManager.default.removeItem(at: url) // AVAssetWriter requires a non-existent file

        assetWriter = try AVAssetWriter(outputURL: url, fileType: .m4a)
        assetWriter.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 1)

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            // 32 kbit/s mono AAC-LC ≈ 10 MB / 40 min per track. Generous for speech;
            // halving from 64k is inaudible on voice. See PRD/01-decisions.md.
            AVEncoderBitRateKey: 32_000,
        ]
        var inputs: [AVAssetWriterInput] = []
        for track in Track.allCases {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            // Only the mix plays. The separate voices are there for the app, not the ear.
            input.marksOutputTrackAsEnabled = (track == .mix)
            guard assetWriter.canAdd(input) else { throw RecordingWriterError.setupFailed }
            assetWriter.add(input)
            inputs.append(input)
        }
        self.inputs = inputs
        rings = Track.allCases.map { _ in AudioRingBuffer(capacity: Int(sampleRate) * 8) }

        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                   channels: 1, interleaved: false)!
        drainCapacity = 8192
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(drainCapacity)) else {
            throw RecordingWriterError.setupFailed
        }
        pcm = buffer

        var asbd = format.streamDescription.pointee
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0,
                                       layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &desc)
        formatDescription = desc

        guard assetWriter.startWriting() else { throw assetWriter.error ?? RecordingWriterError.setupFailed }
        assetWriter.startSession(atSourceTime: .zero)
    }

    func start() {
        running = true
        let thread = Thread { [weak self] in self?.drainLoop() }
        thread.name = "app.typedup.writer"
        thread.qualityOfService = .utility
        self.thread = thread
        thread.start()
    }

    /// How many samples `push` can take right now without dropping any (the fullest track).
    /// Mix thread: no allocation.
    var freeSpace: Int {
        min(rings[Track.mix.rawValue].freeCount, rings[Track.mic.rawValue].freeCount,
            rings[Track.system.rawValue].freeCount)
    }

    /// Called from the mix thread with one chunk of each signal — the same `count` for
    /// all three, so the tracks stay on one timeline. Must not block or allocate.
    func push(mix: UnsafePointer<Float>, mic: UnsafePointer<Float>, system: UnsafePointer<Float>, count: Int) {
        droppedMix += count - rings[Track.mix.rawValue].write(mix, count)
        droppedMic += count - rings[Track.mic.rawValue].write(mic, count)
        droppedSystem += count - rings[Track.system.rawValue].write(system, count)
    }

    /// Stops the drain loop, flushes the rest, and finalizes the file.
    func finish() {
        guard thread != nil else { return }
        running = false
        _ = finished.wait(timeout: .now() + 5.0)
        thread = nil

        inputs.forEach { $0.markAsFinished() }
        let semaphore = DispatchSemaphore(value: 0)
        assetWriter.finishWriting { semaphore.signal() }
        _ = semaphore.wait(timeout: .now() + 10.0)

        // One line per recording that says whether the three tracks really share a
        // timeline. Anything but equal counts and zero drops means they drifted.
        let f = totalFrames
        let consistent = f[0] == f[1] && f[1] == f[2] && droppedMix + droppedMic + droppedSystem == 0
        let line = "tracks: mix \(f[0]) / mic \(f[1]) / system \(f[2]) samples, dropped \(droppedMix) / \(droppedMic) / \(droppedSystem)"
        if consistent {
            Log.record.notice("\(line, privacy: .public)")
        } else {
            Log.record.error("\(line, privacy: .public) — tracks out of sync")
        }
    }

    private func drainLoop() {
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: drainCapacity)
        defer {
            scratch.deallocate()
            finished.signal()
        }

        // Round-robin over the tracks. A track whose input isn't ready is skipped this pass
        // instead of blocking the others: AVAssetWriter interleaves the tracks and may hold
        // one back briefly until the rest catch up.
        while running {
            var wrote = false
            if assetWriter.status == .writing {
                for t in inputs.indices where inputs[t].isReadyForMoreMediaData {
                    let n = rings[t].read(scratch, drainCapacity)
                    if n > 0 { append(scratch, n, track: t); wrote = true }
                }
            }
            if !wrote { usleep(10_000) }
        }
        // Final flush of every track (bounded so we never spin forever).
        var safety = 0
        while safety < 4000 {
            var remaining = false
            var wrote = false
            for t in inputs.indices where rings[t].availableCount > 0 {
                remaining = true
                guard inputs[t].isReadyForMoreMediaData, assetWriter.status == .writing else { continue }
                let n = rings[t].read(scratch, drainCapacity)
                if n > 0 { append(scratch, n, track: t); wrote = true }
            }
            if !remaining { break }
            if !wrote { usleep(5_000); safety += 1 }
        }
    }

    private func append(_ samples: UnsafePointer<Float>, _ count: Int, track t: Int) {
        guard let formatDescription else { return }
        let pts = CMTime(value: totalFrames[t], timescale: CMTimeScale(sampleRate))
        guard let sampleBuffer = PCMEncoding.makeSampleBuffer(
            pcm: pcm, formatDescription: formatDescription, samples: samples, count: count,
            pts: pts, sampleRate: sampleRate) else { return }
        if inputs[t].append(sampleBuffer) {
            totalFrames[t] += Int64(count)
        }
    }
}

/// Builds a `CMSampleBuffer` of mono float32 samples for an AAC `AVAssetWriterInput`.
/// Shared by `RecordingWriter` (the `.m4a`) and `ScreenRecorder` (the video's audio
/// track) so both encode the mixed stream identically.
enum PCMEncoding {
    /// Copies `count` mono float samples into `pcm`, stamps them at `pts`, and wraps
    /// them in a `CMSampleBuffer`. Returns nil on failure.
    static func makeSampleBuffer(pcm: AVAudioPCMBuffer, formatDescription: CMAudioFormatDescription,
                                 samples: UnsafePointer<Float>, count: Int, pts: CMTime,
                                 sampleRate: Double) -> CMSampleBuffer? {
        guard let channel = pcm.floatChannelData else { return nil }
        memcpy(channel[0], samples, count * MemoryLayout<Float>.size)
        pcm.frameLength = AVAudioFrameCount(count)

        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                                   makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDescription,
                                   sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer else { return nil }
        guard CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            bufferList: pcm.mutableAudioBufferList) == noErr else { return nil }
        return sampleBuffer
    }
}
