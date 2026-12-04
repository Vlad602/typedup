import AVFoundation
import Observation
import Synchronization
import RecorderLogic

/// Settings' "Test" by the microphone picker: the level of the picked microphone for 10 seconds, so
/// one sees the app hears it (the Windows app's `microphone.rs`). Nothing is recorded, written or
/// played back: each buffer is looked through for its loudest sample and dropped.
///
/// Never during a recording, and it stops when one starts (as on Windows). Never the first thing
/// that asks macOS for the microphone: `SettingsView` sees to that before `start`.
@MainActor @Observable final class MicrophoneTest {
    static let length: Duration = .seconds(10)
    static let didNotOpen = "The microphone did not open."

    private(set) var isRunning = false
    /// What the meter shows, 0…1 (`MicLevel.meter`).
    private(set) var level = 0.0
    /// What went wrong, shown in place of the meter.
    var message: String?

    /// The test going on; a new number stops the one before.
    @ObservationIgnored private var run = 0

    init() {}

    /// As it looks while testing, with no microphone opened: for `SelfTest.runSnapshots`.
    init(shownAt level: Double) {
        isRunning = true
        self.level = level
    }

    /// `deviceID` nil: the system default. A picked microphone that is not connected does not
    /// open: the test is of that microphone, not of another.
    func start(deviceID: String?) {
        stop()
        message = nil
        guard !AppState.shared.isRecording else {
            message = "Not during a recording."
            return
        }
        guard let listener = Listener(deviceID: deviceID) else {
            Log.app.error("microphone test: the microphone did not open")
            message = Self.didNotOpen
            return
        }
        Log.app.notice("microphone test: \(deviceID == nil ? "system default" : "a chosen device", privacy: .public)")
        let mine = run
        isRunning = true
        Task { [weak self] in
            let started = ContinuousClock.now
            // (`self` is held only for each look at the level: the test ends with its owner.)
            while ContinuousClock.now - started < Self.length, self?.show(listener, run: mine) == true {
                try? await Task.sleep(for: .milliseconds(50))
            }
            listener.stop()
            self?.ended(listener, run: mine)
        }
    }

    func stop() {
        run += 1
        isRunning = false
        level = 0
    }

    /// False: this test is over (stopped, replaced, the microphone is gone, or a recording began).
    private func show(_ listener: Listener, run mine: Int) -> Bool {
        guard run == mine, !listener.gone.load(ordering: .relaxed), !AppState.shared.isRecording else { return false }
        level = MicLevel.meter(peak: Float(bitPattern: listener.peak.exchange(0, ordering: .relaxed)))
        return true
    }

    private func ended(_ listener: Listener, run mine: Int) {
        guard run == mine else { return }   // stopped by hand, or another test took over
        stop()
        // Unplugged mid-test: the test just ends (as on Windows). Never heard: it did not open.
        guard listener.gone.load(ordering: .relaxed), !listener.heard.load(ordering: .relaxed) else { return }
        let why = listener.unreadable.load(ordering: .relaxed) ? "a sample format the meter does not read" : "the microphone did not start"
        Log.app.error("microphone test: \(why, privacy: .public)")
        message = Self.didNotOpen
    }
}

/// One microphone, opened as a recording opens it (`CoreAudioCapture.startMicrophone`), each buffer
/// reduced to its loudest sample. The audio queue takes no lock and allocates nothing: it writes
/// three atomics, which `MicrophoneTest` reads on the main actor.
private final class Listener: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// The loudest sample since it was last taken, as a `Float`'s bits: of two samples that are
    /// not negative, the louder has the larger bits.
    let peak = Atomic<UInt32>(0)
    let heard = Atomic<Bool>(false)
    /// Disconnected, stopped by an error, or never started.
    let gone = Atomic<Bool>(false)
    let unreadable = Atomic<Bool>(false)

    private let session: AVCaptureSession
    private let audio = DispatchQueue(label: "microphone-test.audio")
    /// `startRunning` blocks while the device opens, `stopRunning` while it closes: off the main thread.
    private let control = DispatchQueue(label: "microphone-test.control")
    private var observers: [NSObjectProtocol] = []

    init?(deviceID: String?) {
        let device = if let deviceID { AVCaptureDevice(uniqueID: deviceID) } else { AVCaptureDevice.default(for: .audio) }
        guard let device, let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { return nil }
        self.session = session
        super.init()
        output.setSampleBufferDelegate(self, queue: audio)
        session.beginConfiguration()
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { [weak self] _ in
                self?.gone.store(true, ordering: .relaxed)
            },
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
                self?.gone.store(true, ordering: .relaxed)
            },
        ]
        control.async { [self] in
            session.startRunning()
            if !session.isRunning { gone.store(true, ordering: .relaxed) }
        }
    }

    /// Main actor, once. (Kept alive until the session has stopped: no buffer arrives after it.)
    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        control.async { [self] in session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer),
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return }
        var length = 0
        var bytes: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &length, totalLengthOut: nil, dataPointerOut: &bytes) == kCMBlockBufferNoErr,
              let bytes else { return }
        let flags = stream.mFormatFlags
        // Channels one after another (not interleaved) or sample by sample: the loudest sample is the same.
        let channelsPerFrame = flags & kAudioFormatFlagIsNonInterleaved == 0 ? max(Int(stream.mChannelsPerFrame), 1) : 1
        // shortcut: 32-bit float and 16/32-bit integer samples only (what macOS hands over); any other
        // format ends the test as "did not open" with a log line. Read it in MicLevel.peak when a
        // microphone turns up with one.
        guard stream.mFormatID == kAudioFormatLinearPCM, flags & kAudioFormatFlagIsBigEndian == 0,
              let loudest = MicLevel.peak(UnsafeRawBufferPointer(start: bytes, count: length),
                                          float: flags & kAudioFormatFlagIsFloat != 0,
                                          bytesPerSample: Int(stream.mBytesPerFrame) / channelsPerFrame) else {
            unreadable.store(true, ordering: .relaxed)
            gone.store(true, ordering: .relaxed)
            return
        }
        heard.store(true, ordering: .relaxed)
        peak.max(loudest.bitPattern, ordering: .relaxed)
    }
}
