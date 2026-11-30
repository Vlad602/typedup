import Foundation
import ScreenCaptureKit
import AVFoundation
import CoreMedia

/// A call's two streams through ScreenCaptureKit: system audio (`.audio`) and the microphone
/// (`.microphone`, `captureMicrophone`, macOS 15) — how Typed Up recorded before Core Audio taps
/// (`CallRecorder.Engine`). Needs the "Screen & System Audio Recording" permission.
final class ScreenCaptureKitCapture: NSObject, CallCapture, SCStreamOutput, SCStreamDelegate {
    private let microphoneDeviceID: String?
    private let sampleRate = 48_000
    private var stream: SCStream?
    private weak var sink: CaptureSink?

    private let systemQueue = DispatchQueue(label: "app.typedup.sck.system")
    private let micQueue = DispatchQueue(label: "app.typedup.sck.mic")
    /// Without screen recording there is no stream at all, so its sound says nothing about it.
    let systemPeak: Float? = nil

    init(microphoneDeviceID: String?) {
        self.microphoneDeviceID = microphoneDeviceID
        super.init()
    }

    func start(_ sink: CaptureSink) throws {
        self.sink = sink
        try startStreamNow()
        Log.record.notice("capture: ScreenCaptureKit")
    }

    /// After the system killed the stream (e.g. macOS's low-disk purge stops every
    /// ScreenCaptureKit stream in the OS): it is already stopped, `stopCapture` on it would only
    /// error.
    func restart() throws {
        stream = nil
        try startStreamNow()
    }

    func stop() {
        if let stream {
            let semaphore = DispatchSemaphore(value: 0)
            Task { try? await stream.stopCapture(); semaphore.signal() }
            semaphore.wait()
        }
        stream = nil
    }

    /// Bridges the async setup to the synchronous call site.
    private func startStreamNow() throws {
        let semaphore = DispatchSemaphore(value: 0)
        var setupError: Error?
        Task {
            do { try await self.startStream() } catch { setupError = error }
            semaphore.signal()
        }
        semaphore.wait()
        if let setupError { throw setupError }
    }

    /// Builds and starts the capture stream (system audio + microphone).
    private func startStream() async throws {
        let content = try await SCShareableContent.current
        guard let display = content.displays.first else { throw AudioTapError.noInputDevice }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])

        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.sampleRate = sampleRate
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = true
        // nil = system default input; otherwise the user-picked device (e.g. a
        // virtual mic that Slack is configured to use).
        config.microphoneCaptureDeviceID = microphoneDeviceID
        // We only consume audio, but SCK still runs video — keep it tiny/cheap.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: systemQueue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: micQueue)
        try await stream.startCapture()
        self.stream = stream
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, type == .audio || type == .microphone, let sink,
              let input = sampleBuffer.pcmBuffer() else { return }
        // Host time of the buffer's first sample — the same clock for both streams.
        sink.captured(input, startTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds,
                      from: type == .audio ? .system : .microphone)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        sink?.captureFailed("SCStream stopped with error: \(String(describing: error))")
    }
}
