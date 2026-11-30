import Foundation
import ScreenCaptureKit
import AVFoundation
import CoreMedia
import CoreVideo
import CoreGraphics
import CoreText

enum ScreenRecorderError: Error { case setupFailed }

/// Records the screen (a display or a window) to an H.264 `.mp4` with the meeting
/// audio muxed in. Runs as a SECOND `SCStream` (video-only) independent of
/// `CallRecorder`'s audio stream, so the chosen video target never narrows the
/// meeting audio (a window filter would otherwise restrict system audio to that app).
///
/// Design (see PRD/plans/screen-recording.md):
///  - The video file always spans the full recording length. Segments with no live
///    capture show a black "No picture" placeholder frame.
///  - Frames are emitted by a fixed-fps timer (pull model): the SCStream callback only
///    updates "the latest frame"; the timer stamps whatever is current (live frame or
///    black) at the master clock. This gives even pacing, cheap static content, correct
///    pause behavior, and seamless capture↔placeholder switching.
///  - Master clock = `offset + (mixed audio samples teed in)/sampleRate`. Because the
///    audio tee stops while paused (CallRecorder drops samples), the clock — and thus the
///    video timeline — freezes in lockstep with the audio, no explicit pause needed.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    private let outputURL: URL
    private let sampleRate: Double = 48_000
    private let fps: Int
    private let frameInterval: Double
    private let width: Int
    private let height: Int

    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor

    // Audio track (mixed stream teed from CallRecorder), same AAC as the .m4a.
    // 16 s: a quiet call's held audio arrives in one go when the call comes back (CallRecorder hold).
    private let audioRing = AudioRingBuffer(capacity: 48_000 * 16)
    private let pcm: AVAudioPCMBuffer
    private let drainCapacity = 8192
    private var audioFormatDescription: CMAudioFormatDescription?
    private var audioFramesWritten: Int64 = 0
    private let offsetFrames: Int64
    private var audioThread: Thread?
    private let audioDone = DispatchSemaphore(value: 0)

    // Master clock: offset (seconds) + pushed samples / sampleRate. Written by the
    // audio tee (mixer thread), read by the output timer.
    private let clockLock = NSLock()
    private var pushedSamples: Int64 = 0
    private let offsetSeconds: Double

    // Latest captured frame + whether we're live-capturing (vs. placeholder).
    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var capturing = false
    private let blackBuffer: CVPixelBuffer

    private let videoQueue = DispatchQueue(label: "app.typedup.screen.video")
    private let timerQueue = DispatchQueue(label: "app.typedup.screen.timer")
    private var outputTimer: DispatchSourceTimer?
    private var lastVideoPTS: Double = -1
    private var liveStarted = false   // has the first real (capturing) frame been written?

    private var stream: SCStream?
    private var intentionalStreamStop = false
    private var running = false

    /// Called on the main queue when the capture stream stops unexpectedly (target
    /// window closed, permission revoked, hardware error). AppState reacts by dropping
    /// to the "No picture" placeholder — the video file keeps writing.
    var onError: (() -> Void)?

    // MARK: - Init

    /// - Parameters:
    ///   - firstFilter: the initial capture target (sizes the output for the whole file).
    ///   - offsetSeconds: recorded-time (excluding pauses) already elapsed on the audio
    ///     side when screen capture was enabled. `[0, offset)` is back-filled with the
    ///     placeholder; the audio track starts at `offset` (silent intro — full audio
    ///     lives in the `.m4a`). 0 when the recording started with screen capture.
    ///   - fps: target output frame rate.
    init(outputURL: URL, firstFilter: SCContentFilter, offsetSeconds: Double, fps: Int = 10) throws {
        self.outputURL = outputURL
        self.fps = fps
        self.frameInterval = 1.0 / Double(fps)
        self.offsetSeconds = max(0, offsetSeconds)
        self.offsetFrames = Int64((max(0, offsetSeconds) * sampleRate).rounded())

        let (w, h) = Self.outputSize(for: firstFilter)
        self.width = w
        self.height = h

        guard let black = Self.makeBlackBuffer(width: w, height: h) else {
            throw ScreenRecorderError.setupFailed
        }
        self.blackBuffer = black

        try? FileManager.default.removeItem(at: outputURL) // AVAssetWriter needs a fresh path
        assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        assetWriter.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        // Screen text needs far more bits than natural video to stay crisp. Scale the
        // bitrate with resolution (~0.2 bits/pixel/frame — high for screen content),
        // clamped so tiny windows aren't starved and huge displays don't explode. A long
        // GOP keeps static stretches cheap. Tunable (see PRD/plans/screen-recording.md §4).
        let averageBitRate = min(16_000_000, max(3_000_000, Int(Double(w * h * fps) * 0.2)))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: averageBitRate,
                AVVideoMaxKeyFrameIntervalKey: fps * 5,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ]
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true

        // Same AAC as the .m4a (see RecordingWriter): 32 kbit/s mono is generous for speech.
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = true

        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
        ]
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput,
                                                       sourcePixelBufferAttributes: pbAttrs)

        guard assetWriter.canAdd(videoInput), assetWriter.canAdd(audioInput) else {
            throw ScreenRecorderError.setupFailed
        }
        assetWriter.add(videoInput)
        assetWriter.add(audioInput)

        // Scratch buffer + format description for building audio sample buffers.
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                   channels: 1, interleaved: false)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(drainCapacity)) else {
            throw ScreenRecorderError.setupFailed
        }
        pcm = buffer
        var asbd = format.streamDescription.pointee
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0,
                                       layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &desc)
        audioFormatDescription = desc

        guard assetWriter.startWriting() else { throw assetWriter.error ?? ScreenRecorderError.setupFailed }
        assetWriter.startSession(atSourceTime: .zero)

        super.init()
    }

    // MARK: - Lifecycle

    /// Begin: back-fill the placeholder for `[0, offset)`, start the audio drain and the
    /// fps output timer, then attach the first capture stream. Fast/non-blocking on the
    /// capture side — the file starts immediately (black) and live frames flow in once
    /// the stream is up.
    func start(filter: SCContentFilter) {
        running = true

        // Audio drain thread.
        let thread = Thread { [weak self] in self?.audioDrainLoop() }
        thread.name = "app.typedup.screen.audio"
        thread.qualityOfService = .userInitiated
        audioThread = thread
        thread.start()

        setCapturing(true)
        beginStream(filter: filter)

        // Back-fill the placeholder for the pre-enable stretch on the timer queue, then
        // let the fps timer emit live frames. Enqueuing the back-fill BEFORE resuming the
        // timer (serial queue, FIFO) guarantees it runs first — so all video appends stay
        // on one queue (`lastVideoPTS` needs no lock) and pts stays monotonic. Creating the
        // timer synchronously here (not inside the async block) means `finish()` can always
        // cancel it, even if stop races an enable.
        timerQueue.async { [weak self] in
            guard let self else { return }
            self.backfillPlaceholder(upTo: self.offsetSeconds)
        }
        startOutputTimer()
    }

    /// Stop live capture; keep writing the black "No picture" placeholder to the end.
    func switchToPlaceholder() {
        setCapturing(false)
        endStream(wait: false)
    }

    /// Resume live capture with a (possibly new) target. Output is scaled to the file's
    /// fixed dimensions (chosen at first enable).
    func switchToCapture(filter: SCContentFilter) {
        endStream(wait: false)
        // Drop the stale frame so the timer shows black until the new stream delivers.
        frameLock.lock(); latestPixelBuffer = nil; frameLock.unlock()
        setCapturing(true)
        beginStream(filter: filter)
    }

    /// Finalize: stop capture + timer + audio drain, then close the file. Blocks until
    /// the `.mp4` is written (called from the main actor on stop, like CallRecorder).
    /// Returns true if the file finalized cleanly.
    @discardableResult
    func finish() -> Bool {
        running = false
        endStream(wait: true)

        outputTimer?.cancel()
        outputTimer = nil
        timerQueue.sync {}   // let any in-flight tick complete before we finish inputs

        _ = audioDone.wait(timeout: .now() + 5.0)

        guard assetWriter.status == .writing else {
            return assetWriter.status == .completed
        }
        videoInput.markAsFinished()
        audioInput.markAsFinished()
        let semaphore = DispatchSemaphore(value: 0)
        var ok = false
        assetWriter.finishWriting { [assetWriter] in
            ok = (assetWriter.status == .completed)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 10.0)
        return ok
    }

    // MARK: - Audio tee (called from CallRecorder's mix thread)

    /// Feed the mixed mono stream into the video's audio track. Also advances the master
    /// clock. Runs on the mixer thread (not the realtime IOProc), so the short lock is fine.
    func pushMixedAudio(_ samples: UnsafePointer<Float>, _ count: Int) {
        audioRing.write(samples, count)
        clockLock.lock(); pushedSamples += Int64(count); clockLock.unlock()
    }

    private func currentVideoTime() -> Double {
        clockLock.lock(); let s = pushedSamples; clockLock.unlock()
        return offsetSeconds + Double(s) / sampleRate
    }

    // MARK: - Capture stream

    private func setCapturing(_ value: Bool) {
        frameLock.lock(); capturing = value; frameLock.unlock()
    }

    private func beginStream(filter: SCContentFilter) {
        let config = SCStreamConfiguration()
        config.capturesAudio = false
        config.width = width
        config.height = height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.queueDepth = 5
        config.showsCursor = true
        config.scalesToFit = true

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        } catch {
            Log.screen.error("addStreamOutput failed: \(String(describing: error), privacy: .public)")
            notifyError()
            return
        }
        intentionalStreamStop = false
        self.stream = stream
        Task { [weak self] in
            do {
                try await stream.startCapture()
            } catch {
                Log.screen.error("startCapture failed: \(String(describing: error), privacy: .public)")
                self?.notifyError()
            }
        }
    }

    private func endStream(wait: Bool) {
        guard let stream else { return }
        self.stream = nil
        intentionalStreamStop = true
        if wait {
            let semaphore = DispatchSemaphore(value: 0)
            Task { try? await stream.stopCapture(); semaphore.signal() }
            _ = semaphore.wait(timeout: .now() + 5.0)
        } else {
            Task { try? await stream.stopCapture() }
        }
    }

    private func notifyError() {
        let cb = onError
        DispatchQueue.main.async { cb?() }
    }

    // MARK: - SCStreamOutput / delegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        // Only keep complete frames (skip idle/blank/started sentinels).
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusRaw = attachments[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete else { return }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frameLock.lock(); latestPixelBuffer = imageBuffer; frameLock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Ignore stops from a stream we've already replaced or intentionally stopped
        // (endStream nils/​swaps `self.stream` first) — only the current live stream
        // failing counts as an error worth dropping to the placeholder for.
        guard stream === self.stream, !intentionalStreamStop else { return }
        Log.screen.error("SCStream stopped with error: \(String(describing: error), privacy: .public)")
        notifyError()
    }

    // MARK: - Output timer (fps pacing)

    private func startOutputTimer() {
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        // Fire a little faster than the frame interval; the tick gates actual appends to fps.
        timer.schedule(deadline: .now(), repeating: frameInterval * 0.8)
        timer.setEventHandler { [weak self] in self?.tick() }
        outputTimer = timer
        timer.resume()
    }

    private func tick() {
        guard running, assetWriter.status == .writing, videoInput.isReadyForMoreMediaData else { return }

        frameLock.lock()
        let capturingNow = capturing
        let live = latestPixelBuffer
        frameLock.unlock()

        let pixel: CVPixelBuffer
        var t = currentVideoTime()
        if capturingNow {
            // Warming up (stream hasn't delivered its first frame yet) → emit NOTHING,
            // so a recording that starts with video doesn't flash "No picture".
            guard let live else { return }
            pixel = live
            // Anchor the very first captured frame at this capture's start (offset) so there
            // is real video from the beginning — no black gap before the stream warms up.
            if !liveStarted { t = offsetSeconds }
        } else {
            pixel = blackBuffer   // placeholder — the "No picture" frame
        }

        // Below the frame interval, or frozen (paused → clock not advancing) → skip.
        if lastVideoPTS >= 0, t - lastVideoPTS < frameInterval * 0.9 { return }
        if adaptor.append(pixel, withPresentationTime: CMTime(seconds: t, preferredTimescale: 600)) {
            lastVideoPTS = t
            if capturingNow { liveStarted = true }
        }
    }

    // MARK: - Audio drain

    private func audioDrainLoop() {
        let scratch = UnsafeMutablePointer<Float>.allocate(capacity: drainCapacity)
        defer { scratch.deallocate(); audioDone.signal() }

        while running {
            guard audioInput.isReadyForMoreMediaData, assetWriter.status == .writing else { usleep(5_000); continue }
            let n = audioRing.read(scratch, drainCapacity)
            if n > 0 { appendAudio(scratch, n) } else { usleep(15_000) }
        }
        // Final flush (bounded).
        var safety = 0
        while safety < 4000 {
            let n = audioRing.read(scratch, drainCapacity)
            if n == 0 { break }
            if audioInput.isReadyForMoreMediaData, assetWriter.status == .writing {
                appendAudio(scratch, n)
            } else {
                usleep(5_000); safety += 1
            }
        }
    }

    private func appendAudio(_ samples: UnsafePointer<Float>, _ count: Int) {
        guard let audioFormatDescription else { return }
        // Audio starts at `offset` so it lines up with live video frames; [0, offset)
        // stays silent (the placeholder intro).
        let pts = CMTime(value: offsetFrames + audioFramesWritten, timescale: CMTimeScale(sampleRate))
        guard let sampleBuffer = PCMEncoding.makeSampleBuffer(
            pcm: pcm, formatDescription: audioFormatDescription, samples: samples, count: count,
            pts: pts, sampleRate: sampleRate) else { return }
        if audioInput.append(sampleBuffer) {
            audioFramesWritten += Int64(count)
        }
    }

    // MARK: - Placeholder back-fill

    private func backfillPlaceholder(upTo offset: Double) {
        guard offset > 0 else { return }
        // Cap the number of frames so a long pre-enable stretch stays instant; a held
        // black frame between keyframes is fine for the "No picture" intro.
        let step = max(1.0, offset / 120.0)
        var t = 0.0
        while t < offset {
            appendBlack(atPTS: t)
            t += step
        }
    }

    private func appendBlack(atPTS t: Double) {
        var tries = 0
        while !videoInput.isReadyForMoreMediaData, tries < 200 { usleep(2_000); tries += 1 }
        guard assetWriter.status == .writing else { return }
        let pts = CMTime(seconds: t, preferredTimescale: 600)
        if adaptor.append(blackBuffer, withPresentationTime: pts) {
            lastVideoPTS = t
        }
    }

    // MARK: - Helpers

    /// Output size for the file: the target's NATIVE pixel size (logical points ×
    /// backing scale), long side capped at `maxLongSidePixels`, rounded to even
    /// dimensions (H.264 requirement). Capturing at native Retina resolution — rather
    /// than downscaling to logical points — is what keeps small text readable.
    private static let maxLongSidePixels: CGFloat = 2560

    private static func outputSize(for filter: SCContentFilter) -> (width: Int, height: Int) {
        let scale = CGFloat(filter.pointPixelScale > 0 ? filter.pointPixelScale : 1)
        var w = filter.contentRect.width * scale
        var h = filter.contentRect.height * scale
        if w < 2 || h < 2 { w = 1280; h = 720 }   // defensive fallback
        let longSide = max(w, h)
        if longSide > maxLongSidePixels {
            let k = maxLongSidePixels / longSide
            w *= k; h *= k
        }
        let W = max(2, Int(w.rounded()) & ~1)
        let H = max(2, Int(h.rounded()) & ~1)
        return (W, H)
    }

    /// A reusable black frame with centered "No picture" text (BGRA, drawn via CoreText
    /// off the main thread).
    private static func makeBlackBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess, let pb else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return pb }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo) else { return pb }

        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let fontSize = max(16, CGFloat(min(width, height)) * 0.06)
        let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, fontSize, nil)
        let color = CGColor(red: 1, green: 1, blue: 1, alpha: 0.85)
        let textAttrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color]
        guard let attr = CFAttributedStringCreate(nil, "No picture" as CFString, textAttrs as CFDictionary) else { return pb }
        let line = CTLineCreateWithAttributedString(attr)
        let bounds = CTLineGetBoundsWithOptions(line, [])
        ctx.textPosition = CGPoint(x: (CGFloat(width) - bounds.width) / 2,
                                   y: (CGFloat(height) - bounds.height) / 2)
        CTLineDraw(line, ctx)
        return pb
    }
}
