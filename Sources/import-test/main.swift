// Dev-only: checks of FileImport ("Transcribe a file…") on files of its own making, in a temporary
// folder. The made-up call of the Windows check is its three-track file.
//
//   swift build --product import-test
//   "$(swift build --product import-test --show-bin-path)/import-test" windows/tools/test-call/test-call.m4a
//   … test-call.m4a a.mp4 b.mp3     # and what comes of these files (to try a format by hand)
import AVFoundation
import Foundation
import RecorderAudio

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "ok    \(what)" : "FAIL  \(what)")
    if !ok { failures += 1 }
}

guard CommandLine.arguments.count >= 2 else {
    print("usage: import-test <a recording with three tracks> [files to try…]")
    exit(2)
}
let call = URL(fileURLWithPath: CommandLine.arguments[1])
let files = FileManager.default
let folder = files.temporaryDirectory.appendingPathComponent("typedup-import-\(ProcessInfo.processInfo.processIdentifier)")
try files.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? files.removeItem(at: folder) }

// A second of a tone, 44.1 kHz stereo: another rate and more channels than a recording of ours.
let wav = folder.appendingPathComponent("tone.wav")
do {
    let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
    buffer.frameLength = 44_100
    for channel in 0..<2 {
        for n in 0..<44_100 { buffer.floatChannelData![channel][n] = 0.25 * sin(Float(n % 100) / 100 * 2 * .pi) }
    }
    try AVAudioFile(forWriting: wav, settings: format.settings).write(from: buffer)
}
let text = folder.appendingPathComponent("notes.txt")
try Data("not sound".utf8).write(to: text)

let fromWav = folder.appendingPathComponent("Tone.m4a")
let seconds = try await FileImport.audio(of: wav, to: fromWav)
check(abs(seconds - 1) < 0.1, "a WAV comes out a second long (\(seconds))")
check(await TrackReader.trackCount(fromWav) == 1, "with one track")
check(files.fileExists(atPath: wav.path), "the original is left")

let fromCall = folder.appendingPathComponent("Call.m4a")
let callSeconds = try await FileImport.audio(of: call, to: fromCall)
check(await TrackReader.trackCount(call) == 3, "the call has three tracks")
check(await TrackReader.trackCount(fromCall) == 1, "and comes out with one (\(callSeconds) s)")

let refused = folder.appendingPathComponent("Notes.m4a")
let read = try? await FileImport.audio(of: text, to: refused)
check(read == nil && !files.fileExists(atPath: refused.path), "a file that is not sound is refused, nothing made")
let taken = try? await FileImport.audio(of: wav, to: fromWav)
check(taken == nil, "a name that is taken is not written over")
let left = (try? files.contentsOfDirectory(atPath: folder.path))?.sorted() ?? []
check(left == ["Call.m4a", "Tone.m4a", "notes.txt", "tone.wav"], "nothing else is left in the folder: \(left)")

// Files to try by hand: what comes of each (its name stays out: "file 1", "file 2").
for (n, path) in CommandLine.arguments.dropFirst(2).enumerated() {
    let made = folder.appendingPathComponent("tried-\(n + 1).m4a")
    do {
        let seconds = try await FileImport.audio(of: URL(fileURLWithPath: path), to: made)
        print("file \(n + 1): \(seconds) s, \(await TrackReader.trackCount(made)) track(s)")
    } catch {
        print("file \(n + 1): refused (\(error))")
    }
}

print(failures == 0 ? "all passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
