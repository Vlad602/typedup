import Foundation
import CoreAudio

/// Enumerates audio input devices (microphones, virtual mics, aggregate inputs)
/// so the user can pick which one captures their local voice.
enum AudioDevices {
    struct InputDevice: Identifiable, Hashable {
        let id: String   // CoreAudio device UID (used as SCStreamConfiguration.microphoneCaptureDeviceID)
        let name: String
    }

    static func inputDevices() -> [InputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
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
        guard status == noErr else { return [] }

        var devices: [InputDevice] = []
        var seen = Set<String>()
        for device in ids {
            guard hasInputChannels(device),
                  let uid = cfStringProperty(device, kAudioDevicePropertyDeviceUID),
                  let name = cfStringProperty(device, kAudioObjectPropertyName) else { continue }
            if seen.insert(uid).inserted {
                devices.append(InputDevice(id: uid, name: name))
            }
        }
        return devices
    }

    private static func hasInputChannels(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &dataSize) == noErr, dataSize > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(dataSize), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &dataSize, raw) == noErr else { return false }
        let buffers = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        var channels = 0
        for buffer in buffers { channels += Int(buffer.mNumberChannels) }
        return channels > 0
    }

    private static func cfStringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var dataSize = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &dataSize, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
