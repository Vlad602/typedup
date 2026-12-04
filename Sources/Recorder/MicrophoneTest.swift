import Accessibility
import AVFoundation
import Observation
import Synchronization
import RecorderLogic

/// Settings' "Test" by the microphone picker: the level of the picked microphone for 10 seconds, so
/// one sees the app hears it (the Windows app's `microphone.rs`). Nothing is recorded, written or
/// played back: each buffer is looked through for its loudest sample and dropped.
///
/// Never during a recording or a call, and it stops when one starts: a recording opens the same
/// microphone, and a Bluetooth headset a call plays through would be switched to its hands-free
/// mode by the test. Never the first thing that asks macOS for the microphone: `SettingsView` sees
/// to that before `start`.
@MainActor @Observable final class MicrophoneTest {
    static let length: Duration = .seconds(10)
    static let didNotOpen = "The microphone did not open."
    static let formatNotSupported = "This microphone's format is not supported by the test."
    static let duringRecording = "Not during a recording."
    static let duringCall = "Not during a call."

    private(set) var isRunning = false
    /// What the meter shows, 0…1 (`MicLevel.meter`).
    private(set) var level = 0.0
    /// What went wrong, shown in place of the meter.
    var message: String?

    /// The test going on; a new number stops the one before.
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var listener: Listener?
    @ObservationIgnored private var meter = MicLevel.Meter()
    /// The one test that has a microphone open, for `closeForRecording`.
    private static weak var running: MicrophoneTest?

    init() {}

    /// As it looks while testing, with no microphone opened: for `SelfTest.runSnapshots`.
    init(shownAt level: Double) {
        isRunning = true
        self.level = level
    }

    /// Why a test may not run now, in the words shown.
    private static var busy: String? {
        if AppState.shared.isRecording { return duringRecording }
        // (A call gone quiet is as good as over for the 30 s it is still counted as going on.)
        return AppState.shared.isCallLive ? duringCall : nil
    }

    /// A recording is about to open the microphone (`AppState.startRecording`): the test ends here,
    /// and this returns when the test's device is closed, one stopped a moment ago included, or
    /// after 3 seconds (`CoreAudioCapture.stop` waits as long): a device that hangs opening or
    /// closing must not keep the recording from starting.
    /// (The look every 50 ms sees a recording too, but only after the recorder has opened the device.)
    static func closeForRecording() {
        if let test = running {
            test.end()
            test.say(duringRecording)
        }
        if !Listener.waitUntilClosed() {
            Log.app.notice("microphone test: still closing its microphone after 3 s — the recording starts without waiting")
        }
    }

    /// `deviceID` nil: the system default. A picked microphone that is not connected does not
    /// open: the test is of that microphone, not of another.
    func start(deviceID: String?) {
        end()
        message = nil
        if let busy = Self.busy {
            say(busy)
            return
        }
        guard let listener = Listener(deviceID: deviceID) else {
            Log.app.error("microphone test: the microphone did not open")
            say(Self.didNotOpen)
            return
        }
        Log.app.notice("microphone test: \(deviceID == nil ? "system default" : "a chosen device", privacy: .public)")
        if Self.running !== self { Self.running?.stop() }
        Self.running = self
        self.listener = listener
        meter = MicLevel.Meter()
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

    /// By hand, or the window closed.
    func stop() {
        guard isRunning else { return }
        end()
        Self.announce("Microphone test ended.")
    }

    private func end() {
        run += 1
        isRunning = false
        level = 0
        listener?.stop()
        listener = nil
        if Self.running === self { Self.running = nil }
    }

    /// The words by the button, and the same to a screen reader, which is not looking there.
    private func say(_ text: String) {
        message = text
        Self.announce(text)
    }

    private static func announce(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }

    /// False: this test is over (stopped, replaced, the microphone is gone, or a recording or a call began).
    private func show(_ listener: Listener, run mine: Int) -> Bool {
        guard run == mine, !listener.gone.load(ordering: .sequentiallyConsistent) else { return false }
        if let busy = Self.busy {
            end()
            say(busy)
            return false
        }
        meter.look(buffers: listener.buffers.load(ordering: .relaxed)) {
            Float(bitPattern: listener.peak.exchange(0, ordering: .relaxed))
        }
        if level != meter.level { level = meter.level }
        return true
    }

    private func ended(_ listener: Listener, run mine: Int) {
        guard run == mine else { return }   // stopped by hand, or another test took over
        end()
        // Unplugged mid-test, or the 10 seconds are over: the test just ends (as on Windows).
        guard listener.gone.load(ordering: .sequentiallyConsistent), !listener.heard.load(ordering: .relaxed) else {
            Self.announce("Microphone test ended.")
            return
        }
        // Never heard: a format the meter does not read, or it did not open.
        if listener.unreadable.load(ordering: .sequentiallyConsistent) {
            let kind = listener.unreadableKind.load(ordering: .sequentiallyConsistent)
            let shape = listener.unreadableShape.load(ordering: .sequentiallyConsistent)
            Log.app.error("""
                microphone test: format not supported: id 0x\(String(kind >> 32, radix: 16), privacy: .public) \
                flags 0x\(String(kind & 0xFFFF_FFFF, radix: 16), privacy: .public) \
                bits \(shape >> 40, privacy: .public) bytes per frame \(shape >> 20 & 0xF_FFFF, privacy: .public) \
                channels \(shape & 0xF_FFFF, privacy: .public)
                """)
            say(Self.formatNotSupported)
        } else {
            Log.app.error("microphone test: the microphone did not start")
            say(Self.didNotOpen)
        }
    }
}

/// One microphone, opened as a recording opens it (`CoreAudioCapture.startMicrophone`), each buffer
/// reduced to its loudest sample. The audio queue takes no lock and allocates nothing: it writes
/// atomics, which `MicrophoneTest` reads on the main actor.
private final class Listener: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// The loudest sample since it was last taken, as a `Float`'s bits: of two samples that are
    /// not negative, the louder has the larger bits.
    let peak = Atomic<UInt32>(0)
    /// Buffers so far (it wraps): a look that finds the same number keeps the level it shows.
    let buffers = Atomic<UInt32>(0)
    let heard = Atomic<Bool>(false)
    /// Disconnected, stopped by an error, never started, or a format the meter does not read.
    let gone = Atomic<Bool>(false)
    /// A format `MicLevel.Format` does not read, and which, for the log: the format's id and flags,
    /// then its bits per channel, bytes per frame and channels (20 bits each).
    let unreadable = Atomic<Bool>(false)
    let unreadableKind = Atomic<UInt64>(0)
    let unreadableShape = Atomic<UInt64>(0)

    private let session: AVCaptureSession
    private let audio = DispatchQueue(label: "microphone-test.audio")
    /// `startRunning` blocks while the device opens, `stopRunning` while it closes: off the main
    /// thread. One queue for every test: what waits behind it has seen every device closed.
    private static let control = DispatchQueue(label: "microphone-test.control")
    private var observers: [NSObjectProtocol] = []

    /// True when no test has a device open or opening: each one stopped so far is closed.
    /// False after 3 seconds of waiting for that: the queue closes them when it can.
    static func waitUntilClosed() -> Bool {
        let done = DispatchSemaphore(value: 0)
        control.async { done.signal() }
        return done.wait(timeout: .now() + 3) == .success
    }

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
                self?.gone.store(true, ordering: .sequentiallyConsistent)
            },
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
                self?.gone.store(true, ordering: .sequentiallyConsistent)
            },
        ]
        Self.control.async { [self] in
            session.startRunning()
            if !session.isRunning { gone.store(true, ordering: .sequentiallyConsistent) }
        }
    }

    /// Main actor; a second time changes nothing. The session closes behind its own opening on
    /// the queue. (Kept alive until the session has stopped: no buffer arrives after it.)
    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        Self.control.async { [self] in session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer),
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return }
        var length = 0
        var bytes: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &length, totalLengthOut: nil, dataPointerOut: &bytes) == kCMBlockBufferNoErr,
              let bytes else { return }
        guard let format = MicLevel.Format(stream) else {
            // (Nothing is logged here: the main actor does, from these.)
            unreadableKind.store(UInt64(stream.mFormatID) << 32 | UInt64(stream.mFormatFlags), ordering: .sequentiallyConsistent)
            unreadableShape.store(UInt64(stream.mBitsPerChannel) << 40 | UInt64(stream.mBytesPerFrame & 0xF_FFFF) << 20
                                  | UInt64(stream.mChannelsPerFrame & 0xF_FFFF), ordering: .sequentiallyConsistent)
            unreadable.store(true, ordering: .sequentiallyConsistent)
            gone.store(true, ordering: .sequentiallyConsistent)
            return
        }
        let loudest = MicLevel.peak(UnsafeRawBufferPointer(start: bytes, count: length), as: format)
        heard.store(true, ordering: .relaxed)
        // (The peak before the count: a look that sees the new count finds the peak there.)
        peak.max(loudest.bitPattern, ordering: .relaxed)
        buffers.wrappingAdd(1, ordering: .relaxed)
    }
}
