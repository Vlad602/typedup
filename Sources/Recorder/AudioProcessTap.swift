import Foundation
import CoreAudio

enum AudioTapError: Error, CustomStringConvertible {
    case noInputDevice
    case captureSetupFailed

    var description: String {
        switch self {
        case .noInputDevice: return "No audio input or display available"
        case .captureSetupFailed: return "Audio capture setup failed"
        }
    }
}

/// Detects whether any meeting source (Slack, Zoom, a browser tab, …) is in a
/// call by inspecting its audio processes via Core Audio. Recording itself is
/// handled by `CallRecorder` (Core Audio taps or ScreenCaptureKit).
enum AudioProcessTap {

    /// The enabled sources currently in a call: a source counts when its process
    /// family has BOTH an active input (mic) AND output (playback) stream.
    ///
    /// Requiring both is what makes detection reliable:
    ///  - muting keeps both streams open, so a muted call still counts;
    ///  - a voice message / dictation is input-only → ignored;
    ///  - a notification sound or music is output-only → ignored;
    ///  - on leaving, it goes false as soon as *either* stream drops, so a
    ///    lingering output stream can't delay the stop.
    ///
    /// Enumerates the process list once, then tests each enabled source against it
    /// (input and output may sit in *different* processes of the same family — the
    /// main app plus its Electron/Chromium/WebKit helpers).
    static func activeSources(_ enabled: [MeetingSource]) -> [MeetingSource] {
        let processes: [(bundle: String, input: Bool, output: Bool)] = allProcessObjectIDs().compactMap { id in
            guard let bundle = bundleID(of: id) else { return nil }
            return (bundle, isRunningInput(id), isRunningOutput(id))
        }
        return enabled.filter { source in
            let family = processes.filter { proc in
                source.bundlePrefixes.contains { proc.bundle.hasPrefix($0) }
            }
            return family.contains(where: \.input) && family.contains(where: \.output)
        }
    }

    // MARK: - Core Audio property helpers

    static func allProcessObjectIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &dataSize) == noErr else { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }

        var ids = [AudioObjectID](repeating: 0, count: count)
        let status = ids.withUnsafeMutableBytes { raw -> OSStatus in
            AudioObjectGetPropertyData(system, &address, 0, nil, &dataSize, raw.baseAddress!)
        }
        return status == noErr ? ids : []
    }

    static func bundleID(of objectID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var dataSize = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func isRunningInput(_ objectID: AudioObjectID) -> Bool {
        runningFlag(objectID, kAudioProcessPropertyIsRunningInput)
    }

    static func isRunningOutput(_ objectID: AudioObjectID) -> Bool {
        runningFlag(objectID, kAudioProcessPropertyIsRunningOutput)
    }

    private static func runningFlag(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value) == noErr else { return false }
        return value != 0
    }
}
