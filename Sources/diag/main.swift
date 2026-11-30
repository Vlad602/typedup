import Foundation
import CoreAudio
import Darwin

func scalar<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
    var address = AudioObjectPropertyAddress(mSelector: selector,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
    return status == noErr ? value : nil
}

func cfString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var address = AudioObjectPropertyAddress(mSelector: selector,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<CFString?>.size)
    var value: Unmanaged<CFString>?
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
    }
    guard status == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
}

func processName(_ pid: pid_t) -> String {
    guard pid > 0 else { return "?" }
    var buf = [CChar](repeating: 0, count: 1024)
    let n = proc_name(pid, &buf, UInt32(buf.count))
    return n > 0 ? String(cString: buf) : "?"
}

func processList() -> [AudioObjectID] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var ids = [AudioObjectID](repeating: 0, count: count)
    let ok = ids.withUnsafeMutableBytes {
        AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!) == noErr
    }
    return ok ? ids : []
}

func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioObjectID? {
    let dev = scalar(AudioObjectID(kAudioObjectSystemObject), selector, AudioObjectID(0)) ?? 0
    return dev != 0 ? dev : nil
}

func runningSomewhere(_ device: AudioObjectID) -> Bool {
    (scalar(device, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) ?? 0) != 0
}

func deviceLine(_ label: String, _ selector: AudioObjectPropertySelector) {
    guard let dev = defaultDevice(selector) else { print("\(label): none"); return }
    let uid = cfString(dev, kAudioDevicePropertyDeviceUID) ?? "?"
    print("\(label): runningSomewhere=\(runningSomewhere(dev) ? "YES" : "no")  uid=\(uid)")
}

func snapshot() {
    deviceLine("DEFAULT INPUT (mic) ", kAudioHardwarePropertyDefaultInputDevice)
    deviceLine("DEFAULT OUTPUT      ", kAudioHardwarePropertyDefaultOutputDevice)
    let ids = processList()
    print("=== \(ids.count) audio process objects ===")
    for id in ids {
        let pid = scalar(id, kAudioProcessPropertyPID, pid_t(0)) ?? -1
        let bundle = cfString(id, kAudioProcessPropertyBundleID) ?? "(nil)"
        let running = (scalar(id, kAudioProcessPropertyIsRunning, UInt32(0)) ?? 0) != 0
        let input = (scalar(id, kAudioProcessPropertyIsRunningInput, UInt32(0)) ?? 0) != 0
        let output = (scalar(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0) != 0
        let name = processName(pid)
        let active = (input || output) ? "  <<< ACTIVE" : ""
        let tag = (bundle.lowercased().contains("slack") || bundle.lowercased().contains("tinyspeck")
                   || name.lowercased().contains("slack")) ? "  [SLACK]" : ""
        print(String(format: "pid=%-6d run=%@ in=%@ out=%@  bundle=%-45@ name=%@%@%@",
                     pid, running ? "Y" : "·", input ? "Y" : "·", output ? "Y" : "·",
                     bundle, name, tag, active))
    }
}

// Mirror of MeetingSources.swift (the diag target is standalone — it can't import
// the Recorder module). Keep in sync when the registry changes.
let meetingSources: [(id: String, prefixes: [String])] = [
    ("slack",   ["com.tinyspeck.slackmacgap"]),
    ("zoom",    ["us.zoom.xos"]),
    ("teams",   ["com.microsoft.teams"]),
    ("webex",   ["Cisco-Systems.Spark"]),
    ("discord", ["com.hnc.Discord"]),
    ("telegram", ["com.tdesktop.Telegram", "ru.keepcoder.Telegram"]),
    ("chrome",  ["com.google.Chrome"]),
    ("edge",    ["com.microsoft.edgemac"]),
    ("brave",   ["com.brave.Browser"]),
    ("arc",     ["company.thebrowser.Browser"]),
    ("opera",   ["com.operasoftware.Opera"]),
    ("vivaldi", ["com.vivaldi.Vivaldi"]),
    ("yandex",  ["ru.yandex.desktop.yandex-browser"]),
    ("firefox", ["org.mozilla.firefox"]),
    ("safari",  ["com.apple.Safari", "com.apple.WebKit"]),
]

func compact(_ tick: Int) {
    let mic = defaultDevice(kAudioHardwarePropertyDefaultInputDevice).map { runningSomewhere($0) ? "YES" : "no" } ?? "?"

    // Snapshot every audio process once, then test each source family.
    let procs: [(bundle: String, input: Bool, output: Bool, pid: pid_t)] = processList().compactMap { id in
        guard let bundle = cfString(id, kAudioProcessPropertyBundleID) else { return nil }
        let input = (scalar(id, kAudioProcessPropertyIsRunningInput, UInt32(0)) ?? 0) != 0
        let output = (scalar(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0) != 0
        let pid = scalar(id, kAudioProcessPropertyPID, pid_t(0)) ?? -1
        return (bundle, input, output, pid)
    }

    var parts: [String] = []
    var active: [String] = []
    for source in meetingSources {
        let family = procs.filter { proc in source.prefixes.contains { proc.bundle.hasPrefix($0) } }
        let detail = family.filter { $0.input || $0.output }
            .map { "\($0.pid)[in=\($0.input ? "Y" : "n"),out=\($0.output ? "Y" : "n")]" }
        guard !detail.isEmpty else { continue }
        parts.append("\(source.id):\(detail.joined(separator: ","))")
        if family.contains(where: \.input) && family.contains(where: \.output) { active.append(source.id) }
    }

    let verdict = active.isEmpty ? "—" : active.joined(separator: "+")
    print(String(format: "t=%2d  mic=%-3@  detect=%-14@  %@", tick, mic, verdict,
                 parts.isEmpty ? "idle" : parts.joined(separator: " ")))
}

func taptest(_ mode: String, seconds: Int) {
    let tap: CATapDescription
    if mode == "global" {
        tap = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        print("tap mode: GLOBAL (all system output)")
    } else {
        let ids = processList().filter { (cfString($0, kAudioProcessPropertyBundleID) ?? "").hasPrefix(mode) }
        guard !ids.isEmpty else { print("no processes for prefix \(mode)"); return }
        print("tap mode: \(ids.count) procs with prefix \(mode)")
        tap = CATapDescription(monoMixdownOfProcesses: ids)
    }
    tap.uuid = UUID()
    tap.isPrivate = true
    tap.muteBehavior = .unmuted

    var tapID = AudioObjectID(0)
    guard AudioHardwareCreateProcessTap(tap, &tapID) == noErr else { print("tap create failed"); return }
    defer { AudioHardwareDestroyProcessTap(tapID) }

    guard let micID = defaultDevice(kAudioHardwarePropertyDefaultInputDevice),
          let micUID = cfString(micID, kAudioDevicePropertyDeviceUID) else { print("no mic"); return }

    let desc: [String: Any] = [
        kAudioAggregateDeviceNameKey: "Taptest",
        kAudioAggregateDeviceUIDKey: "app.typedup.taptest.\(tap.uuid.uuidString)",
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceMainSubDeviceKey: micUID,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: micUID, kAudioSubDeviceDriftCompensationKey: 0]],
        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tap.uuid.uuidString, kAudioSubTapDriftCompensationKey: 1]],
    ]
    var aggID = AudioObjectID(0)
    guard AudioHardwareCreateAggregateDevice(desc as CFDictionary, &aggID) == noErr else { print("agg create failed"); return }
    defer { AudioHardwareDestroyAggregateDevice(aggID) }

    print("aggregate sampleRate=\(scalar(aggID, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0)")

    var peaks: [Float] = []
    let lock = NSLock()
    var ioID: AudioDeviceIOProcID?
    let block: AudioDeviceIOBlock = { _, inData, _, _, _ in
        let bl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        lock.lock(); defer { lock.unlock() }
        if peaks.count != bl.count { peaks = Array(repeating: 0, count: bl.count) }
        var bi = 0
        for buf in bl {
            if let raw = buf.mData {
                let n = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                let s = raw.assumingMemoryBound(to: Float.self)
                var pk: Float = 0, i = 0
                while i < n { let a = Swift.abs(s[i]); if a > pk { pk = a }; i += 1 }
                if bi < peaks.count { peaks[bi] = Swift.max(peaks[bi], pk) }
            }
            bi += 1
        }
    }
    guard AudioDeviceCreateIOProcIDWithBlock(&ioID, aggID, nil, block) == noErr, let ioID else { print("ioproc failed"); return }
    AudioDeviceStart(aggID, ioID)
    print("capturing \(seconds)s — peaks [buffer0=mic, buffer1=tap]:")
    for _ in 0..<seconds {
        Thread.sleep(forTimeInterval: 1)
        lock.lock()
        print("  \(peaks.map { String(format: "%.4f", $0) })")
        peaks = Array(repeating: 0, count: peaks.count)
        lock.unlock()
    }
    AudioDeviceStop(aggID, ioID)
    AudioDeviceDestroyIOProcID(aggID, ioID)
}

func inputDeviceList() {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    _ = ids.withUnsafeMutableBytes { AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!) }
    print("=== input devices ===")
    for dev in ids {
        var sc = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                            mScope: kAudioObjectPropertyScopeInput,
                                            mElement: kAudioObjectPropertyElementMain)
        var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &sc, 0, nil, &sz) == noErr, sz > 0 else { continue }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &sc, 0, nil, &sz, raw) == noErr else { continue }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        var ch = 0
        for b in abl { ch += Int(b.mNumberChannels) }
        guard ch > 0 else { continue }
        let name = cfString(dev, kAudioObjectPropertyName) ?? "?"
        let uid = cfString(dev, kAudioDevicePropertyDeviceUID) ?? "?"
        print("  \(name)  [\(ch)ch]  uid=\(uid)")
    }
}

if CommandLine.arguments.contains("--inputs") {
    inputDeviceList()
} else if let idx = CommandLine.arguments.firstIndex(of: "--taptest") {
    let mode = (idx + 1 < CommandLine.arguments.count) ? CommandLine.arguments[idx + 1] : "global"
    taptest(mode, seconds: 8)
} else if CommandLine.arguments.contains("--watch") {
    print("Watching 25s @1s. `detect=` = sources the app would treat as in-call (input AND output).\n")
    for tick in 0..<25 {
        compact(tick)
        Thread.sleep(forTimeInterval: 1)
    }
} else {
    snapshot()
}
