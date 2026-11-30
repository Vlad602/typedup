import Foundation
import Accelerate
import AVFoundation
import CoreAudio
import CoreMedia
import Darwin
import RecorderLogic

/// A call's two streams through Core Audio, under the "System Audio Recording Only" permission —
/// no screen recording (`CallRecorder.Engine.coreAudio`; the plan: `PRD/plans/tap-recording.md`):
///  - everyone else: a tap on the sound of every program but this one (`CATapDescription`, stereo,
///    as ScreenCaptureKit gave it), read through a private aggregate device that runs on the
///    default output's clock (`Clock`). The tap mixes the programs themselves, not one device: a
///    call that plays into headphones other than the default ones is heard too;
///  - the owner: the microphone through `AVCaptureSession` — the one picked in Settings, else the
///    system default, followed when it changes mid-call.
///
/// macOS asks about system audio the first time an app gets a tap going, and that waits for the
/// answer (the question closes itself after a minute; on macOS 27.2 the call held up is
/// `AudioDeviceStart`, not the making of the tap). So setting up runs on a queue of its own:
/// `start` waits for it `startWait` at most, and a failure after that goes to the sink.
///
/// A watchdog stands in for ScreenCaptureKit's "the stream stopped": no system audio for
/// `systemStall` seconds — say the output device whose clock the aggregate ran on was unplugged —
/// is `captureFailed`, and `AppState` restarts the capture into the same file. The microphone is
/// restarted here, without that: `MicAlignment` fills its gap with silence.
final class CoreAudioCapture: NSObject, CallCapture, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let microphoneDeviceID: String?
    /// False only in the dev trial of the system-audio permission (`SystemAudioTrial`), which must
    /// not bring macOS's question about the microphone along.
    private let withMicrophone: Bool
    private weak var sink: CaptureSink?

    /// Setting up and tearing down, in order; also the watchdog and the device listeners.
    private let control = DispatchQueue(label: "app.typedup.capture.control")
    private let systemQueue = DispatchQueue(label: "app.typedup.capture.system", qos: .userInteractive)
    private let micQueue = DispatchQueue(label: "app.typedup.capture.mic", qos: .userInitiated)

    private let startWait: TimeInterval = 3
    private let systemStall = 3.0
    private let micStall = 5.0

    // Control queue only.
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var session: AVCaptureSession?
    private var micObservers: [NSObjectProtocol] = []
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var watchdog: DispatchSourceTimer?
    private var watching = false
    private var lastMicRestart = 0.0
    private var micRestarts = 0

    // Set before the IO starts, then read on the system queue only.
    private var tapBufferIndex = 0
    private var tapFormat: AVAudioFormat?
    private var staging: AVAudioPCMBuffer?
    // Mic queue: the clock its timestamps are on (`AVCaptureSession.synchronizationClock`).
    private var micClock: CMClock?

    // Any thread, under `flowLock`.
    private let flowLock = NSLock()
    private var delivering = false
    private var stopRequested = false
    private var lastSystem = 0.0, lastMic = 0.0
    private var systemFrames = 0, micBuffers = 0
    private var loudest: Float = 0

    var systemPeak: Float? {
        flowLock.lock(); defer { flowLock.unlock() }
        return loudest
    }

    init(microphoneDeviceID: String?, withMicrophone: Bool = true) {
        self.microphoneDeviceID = microphoneDeviceID
        self.withMicrophone = withMicrophone
        super.init()
    }

    // MARK: - CallCapture

    func start(_ sink: CaptureSink) throws {
        self.sink = sink
        try begin()
    }

    func restart() throws {
        try begin()
    }

    func stop() {
        flowLock.lock(); delivering = false; stopRequested = true; flowLock.unlock()
        let done = DispatchSemaphore(value: 0)
        control.async {
            self.tearDown()
            done.signal()
        }
        if done.wait(timeout: .now() + 3) == .timedOut {
            // Only while macOS's question is up: the tap is torn down as soon as it is answered.
            Log.record.notice("capture: stopping once macOS's question about system audio is answered")
        }
        flowLock.lock()
        let system = Double(systemFrames) / 48_000, mics = micBuffers, peak = loudest
        flowLock.unlock()
        let level = peak > 0 ? String(format: "%.0f dB", 20 * log10(peak)) : "exact zeros"
        Log.record.notice("capture: system audio \(system, format: .fixed(precision: 0), privacy: .public)s, loudest \(level, privacy: .public); microphone \(mics, privacy: .public) buffers, restarts \(self.micRestarts, privacy: .public)")
    }

    /// Tears down whatever runs, sets up anew, and waits `startWait` for it.
    private func begin() throws {
        flowLock.lock(); stopRequested = false; flowLock.unlock()
        let result = SetupResult()
        let done = DispatchSemaphore(value: 0)
        control.async {
            self.tearDown()
            var failure: Error?
            do { try self.setUp() } catch {
                failure = error
                self.tearDown()
            }
            if result.finish(failure), let failure {
                // Nobody waits for the answer any more: it goes the way a stopped stream goes.
                self.sink?.captureFailed(String(describing: failure))
            }
            done.signal()
        }
        if done.wait(timeout: .now() + startWait) == .timedOut, result.abandon() {
            Log.record.notice("capture: waiting for macOS's answer about system audio — the recording starts with it")
            return
        }
        if let failure = result.failure { throw failure }
    }

    // MARK: - Setting up

    private func setUp() throws {
        // 1. The tap. Getting the first one going waits for macOS's question to be answered —
        // somewhere between here and the start of its sound (step 4).
        let ownProcess = Self.processObject(pid: getpid())
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcess.map { [$0] } ?? [])
        description.name = "\(AppInfo.name): the call"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        let asked = Date()
        var newTap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &newTap)
        guard status == noErr else { throw CaptureError("the tap was not made", status) }
        tap = newTap
        guard !stopWasRequested else { return }   // the recording ended meanwhile; tearing down is queued

        guard var asbd = Self.tapStreamFormat(tap) else { throw CaptureError("the tap has no format", 0) }
        guard let format = AVAudioFormat(streamDescription: &asbd), format.channelCount > 0 else {
            throw CaptureError("the tap's format is not one AVAudioFormat takes", 0)
        }
        guard format.isInterleaved || format.channelCount == 1 else {
            throw CaptureError("the tap's format is not interleaved: \(format)", 0)
        }

        // 2. The aggregate device that carries it, on the output device's clock.
        let output = Self.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        let outputUID = output.flatMap { Self.string($0, kAudioDevicePropertyDeviceUID) }
        var composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "\(AppInfo.name) call audio",
            kAudioAggregateDeviceUIDKey: "\(AppPaths.bundleID).call-audio.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        let clock = Self.aggregateClock
        if let outputUID {
            switch clock {
            case .device:
                composition[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
                composition[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
            case .clockOnly:
                composition[kAudioAggregateDeviceClockDeviceKey] = outputUID
            case .tapOnly:
                break
            }
        }
        var newAggregate = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(composition as CFDictionary, &newAggregate)
        guard status == noErr else { throw CaptureError("the aggregate device was not made", status) }
        aggregate = newAggregate

        // 3. Which of its input buffers is the tap's. With `clockOnly` the only one; with the
        // output device as a member its own inputs (a headset's mic) come along — the last one
        // with the tap's channel count then.
        let inputs = Self.inputChannels(aggregate)
        guard let index = inputs.lastIndex(of: Int(format.channelCount)) else {
            throw CaptureError("no input with the tap's \(format.channelCount) channels: \(inputs)", 0)
        }
        tapBufferIndex = index
        tapFormat = format
        staging = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)

        // 4. The IO: hands each cycle's tap audio to the sink.
        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, systemQueue) { [weak self] _, input, inputTime, _, _ in
            self?.systemIO(input, inputTime)
        }
        guard status == noErr, let proc else { throw CaptureError("no IO for the aggregate device", status) }
        ioProc = proc
        var now = Self.now()
        flowLock.lock()
        if !stopRequested { delivering = true; lastSystem = now; lastMic = now }
        flowLock.unlock()
        status = AudioDeviceStart(aggregate, proc)
        guard status == noErr else { throw CaptureError("the aggregate device did not start", status) }
        let waited = Date().timeIntervalSince(asked)
        if waited >= 1 {
            Log.record.notice("capture: system audio started after \(waited, format: .fixed(precision: 0), privacy: .public)s — macOS asked about it")
        }
        guard !stopWasRequested else { return }   // ended while macOS was asking; tearing down is queued
        // The watchdog counts from now, not from before the question.
        now = Self.now()
        flowLock.lock(); lastSystem = max(lastSystem, now); lastMic = now; flowLock.unlock()

        // 5. The microphone.
        if withMicrophone {
            startMicrophone()
            if microphoneDeviceID == nil { followDefaultInput() }
        }

        Log.record.notice("capture: Core Audio tap \(format.sampleRate, format: .fixed(precision: 0), privacy: .public) Hz \(format.channelCount, privacy: .public) ch, input \(index + 1, privacy: .public) of \(inputs.count, privacy: .public), clock \(outputUID == nil ? "none (no output device)" : clock.rawValue, privacy: .public), own process \(ownProcess == nil ? "not excluded (no audio object)" : "excluded", privacy: .public)")
        startWatchdog()
    }

    private var stopWasRequested: Bool {
        flowLock.lock(); defer { flowLock.unlock() }
        return stopRequested
    }

    private func tearDown() {
        watchdog?.cancel()
        watchdog = nil
        watching = false
        flowLock.lock(); delivering = false; flowLock.unlock()
        stopFollowingDefaultInput()
        stopMicrophone()
        if let ioProc {
            AudioDeviceStop(aggregate, ioProc)
            AudioDeviceDestroyIOProcID(aggregate, ioProc)
        }
        ioProc = nil
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    // MARK: - System audio

    /// System queue, every IO cycle of the aggregate device.
    private func systemIO(_ input: UnsafePointer<AudioBufferList>, _ inputTime: UnsafePointer<AudioTimeStamp>) {
        let now = Self.now()
        flowLock.lock()
        let deliver = delivering
        if deliver { lastSystem = now }
        flowLock.unlock()
        guard deliver, let format = tapFormat, let sink else { return }

        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard tapBufferIndex < list.count, let data = list[tapBufferIndex].mData else { return }
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        let frames = Int(list[tapBufferIndex].mDataByteSize) / max(bytesPerFrame, 1)
        guard frames > 0 else { return }
        if staging == nil || Int(staging!.frameCapacity) < frames {
            staging = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        }
        guard let buffer = staging, let target = buffer.mutableAudioBufferList.pointee.mBuffers.mData else { return }
        memcpy(target, data, frames * bytesPerFrame)
        buffer.frameLength = AVAudioFrameCount(frames)
        var top: Float = 0
        if format.commonFormat == .pcmFormatFloat32 {
            vDSP_maxmgv(target.assumingMemoryBound(to: Float.self), 1, &top,
                        vDSP_Length(frames * Int(format.channelCount)))
        }

        let time = inputTime.pointee
        let start = time.mFlags.contains(.hostTimeValid)
            ? CMClockMakeHostTimeFromSystemUnits(time.mHostTime).seconds : .nan
        flowLock.lock(); systemFrames += frames; loudest = max(loudest, top); flowLock.unlock()
        sink.captured(buffer, startTime: start, from: .system)
    }

    // MARK: - Microphone

    /// Control queue. A failure is logged, not thrown: the call's other side is recorded either
    /// way, and the watchdog tries the microphone again.
    private func startMicrophone() {
        var device: AVCaptureDevice?
        if let id = microphoneDeviceID {
            device = AVCaptureDevice(uniqueID: id)
            if device == nil { Log.record.error("capture: the microphone picked in Settings is not connected — the system default instead") }
        }
        if device == nil { device = AVCaptureDevice.default(for: .audio) }
        guard let device else {
            Log.record.error("capture: no microphone")
            return
        }
        let session = AVCaptureSession()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureAudioDataOutput()
            output.setSampleBufferDelegate(self, queue: micQueue)
            session.beginConfiguration()
            guard session.canAddInput(input), session.canAddOutput(output) else {
                session.commitConfiguration()
                Log.record.error("capture: the microphone cannot be added to a capture session")
                return
            }
            session.addInput(input)
            session.addOutput(output)
            session.commitConfiguration()
        } catch {
            Log.record.error("capture: the microphone did not open: \(String(describing: error), privacy: .public)")
            return
        }
        micQueue.sync { micClock = session.synchronizationClock }
        let center = NotificationCenter.default
        micObservers = [
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { [weak self] _ in
                self?.control.async { self?.restartMicrophone("the microphone was disconnected") }
            },
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey].map { String(describing: $0) } ?? "?"
                self?.control.async { self?.restartMicrophone("the microphone stopped: \(error)") }
            },
        ]
        session.startRunning()
        self.session = session
        let now = Self.now()
        flowLock.lock(); lastMic = now; flowLock.unlock()
        Log.record.notice("capture: microphone \(self.microphoneDeviceID == nil ? "system default" : (device.uniqueID == self.microphoneDeviceID ? "picked in Settings" : "system default"), privacy: .public)")
    }

    private func stopMicrophone() {
        for observer in micObservers { NotificationCenter.default.removeObserver(observer) }
        micObservers = []
        session?.stopRunning()
        session = nil
    }

    /// Control queue: a new session on the device there is now.
    private func restartMicrophone(_ reason: String) {
        guard aggregate != kAudioObjectUnknown else { return }   // torn down meanwhile
        let now = Self.now()
        guard now - lastMicRestart >= 2 else { return }
        lastMicRestart = now
        micRestarts += 1
        Log.record.notice("capture: restarting the microphone — \(reason, privacy: .public)")
        stopMicrophone()
        startMicrophone()
    }

    /// With the system default microphone: when the default changes (headphones put on), so does
    /// the recording.
    private func followDefaultInput() {
        var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.restartMicrophone("the system's default microphone changed")
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, control, listener) == noErr {
            defaultInputListener = listener
        }
    }

    private func stopFollowingDefaultInput() {
        guard let listener = defaultInputListener else { return }
        var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, control, listener)
        defaultInputListener = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = Self.now()
        flowLock.lock()
        let deliver = delivering
        if deliver { lastMic = now; micBuffers += 1 }
        flowLock.unlock()
        guard deliver, sampleBuffer.isValid, let sink, let input = sampleBuffer.pcmBuffer() else { return }
        var time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if let clock = micClock { time = CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock()) }
        sink.captured(input, startTime: time.seconds, from: .microphone)
    }

    // MARK: - Watchdog

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.watch() }
        watchdog = timer
        watching = true
        timer.resume()
    }

    private func watch() {
        guard watching else { return }
        let now = Self.now()
        flowLock.lock(); let system = lastSystem, mic = lastMic; flowLock.unlock()
        if now - system > systemStall {
            watching = false
            watchdog?.cancel()
            watchdog = nil
            sink?.captureFailed("no system audio for \(Int(systemStall)) s (the output device gone?)")
            return
        }
        if withMicrophone, now - mic > micStall { restartMicrophone("no microphone audio for \(Int(micStall)) s") }
    }

    // MARK: - Core Audio helpers

    /// How the aggregate device keeps time. `clockOnly`: the default output is its clock and
    /// nothing else — none of the device's own streams come along, so a headset's microphone is
    /// never opened by us (a Bluetooth one would drop to its call quality for it), and the tap's is
    /// the only input. `device`: the output device as a member too (Apple's sample code, AudioCap).
    /// `tapOnly`: no clock device. All three recorded alike on 2026-11-13 (8 s, a tone, MacBook
    /// speakers). Hidden, for diagnosis: `defaults write app.typedup.mac tapClock -string device`.
    enum Clock: String { case device, clockOnly, tapOnly }
    static var aggregateClock: Clock {
        UserDefaults.standard.string(forKey: "tapClock").flatMap(Clock.init(rawValue:)) ?? .clockOnly
    }

    private static func now() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioObjectID? {
        var address = address(selector)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    /// This process's audio object, to leave its own sound out of the tap.
    static func processObject(pid: pid_t) -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    static func tapStreamFormat(_ tap: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = address(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        return AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format) == noErr ? format : nil
    }

    /// Channels of each input buffer the device's IO gets, in order.
    static func inputChannels(_ device: AudioObjectID) -> [Int] {
        var address = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }
}

struct CaptureError: Error, CustomStringConvertible {
    let description: String
    init(_ what: String, _ status: OSStatus) {
        description = status == 0 ? what : "\(what): status \(status)"
    }
}

/// `begin()`'s handshake with its setup: who finished first, and how it went.
private final class SetupResult {
    private let lock = NSLock()
    private var done = false
    private var abandoned = false
    private var error: Error?

    /// The setup is over. True if the starter had stopped waiting for it.
    func finish(_ error: Error?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        done = true
        self.error = error
        return abandoned
    }

    /// The starter stops waiting. False if the setup is over already.
    func abandon() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        abandoned = true
        return true
    }

    var failure: Error? {
        lock.lock(); defer { lock.unlock() }
        return error
    }
}
