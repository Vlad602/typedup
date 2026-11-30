// Dev-only: rebuilds the mix of an existing 3-track recording with CallMixer — the same code the
// app records with — to check echo cancellation on real calls without making one.
//
//   swift build -c release --product echo-remix
//   .build/release/echo-remix <recording.m4a> <out-dir> [--no-aec] [--no-level]
//       [--headroom dB] [--max-gain dB] [--initial-gain dB] [--rate dB/s] [--noise dBFS] [--mix-gain x]
//
// Reads track 2 (raw mic) and track 3 (raw system audio), writes raw mono float32 at 48 kHz:
// <out-dir>/mix.f32, mic.f32, clean.f32 (mic after AEC + noise suppression + level), system.f32 — all
// on the input's timeline. Prints the echo canceller's summary and the processing speed.
import Foundation
import RecorderAudio

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: echo-remix <recording.m4a> <out-dir> [--no-aec] [--no-level] [--headroom dB] [--max-gain dB] [--initial-gain dB] [--rate dB/s] [--noise dBFS] [--mix-gain x]\n".data(using: .utf8)!)
    exit(2)
}
let inURL = URL(fileURLWithPath: args[0])
let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
let aec = !args.contains("--no-aec")
// The app's mix levels the mic; --no-level mixes it as the transcription sees it.
func opt(_ name: String) -> Float? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return Float(args[i + 1])
}
var micLevel: CallMixer.MicLevel? = args.contains("--no-level") ? nil : .standard
if let v = opt("--headroom") { micLevel?.headroomDB = v }
if let v = opt("--max-gain") { micLevel?.maxGainDB = v }
if let v = opt("--initial-gain") { micLevel?.initialGainDB = v }
if let v = opt("--rate") { micLevel?.maxChangeDBPerSecond = v }
if let v = opt("--noise") { micLevel?.maxNoiseDBFS = v }
if let v = opt("--mix-gain") { micLevel?.mixGain = v }
let sampleRate = 48_000

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
func sink(_ name: String) -> FileHandle {
    let url = outDir.appendingPathComponent(name)
    FileManager.default.createFile(atPath: url.path, contents: nil)
    guard let h = try? FileHandle(forWritingTo: url) else { fail("cannot write \(url.path)") }
    return h
}
let sinks = (mix: sink("mix.f32"), mic: sink("mic.f32"), clean: sink("clean.f32"), system: sink("system.f32"))
var written = 0
func write(_ h: FileHandle, _ p: UnsafePointer<Float>, _ n: Int) {
    h.write(Data(bytes: p, count: n * MemoryLayout<Float>.size))
}

let mixer = CallMixer(sampleRate: sampleRate, echoCancellation: aec, micLevel: micLevel) { mix, mic, clean, system, n in
    write(sinks.mix, mix, n); write(sinks.mic, mic, n); write(sinks.clean, clean, n); write(sinks.system, system, n)
    written += n
}

let began = Date()
var read = 0
do {
    try await TrackReader.streamPair(inURL, 1, 2, sampleRate: sampleRate) { mic, system, n in
        mixer.process(system: system, mic: mic, count: n)
        read += n
    }
} catch {
    fail("cannot read \(inURL.path): \(error)")
}
mixer.finish()

let seconds = Double(read) / Double(sampleRate)
let took = Date().timeIntervalSince(began)
print("in \(read) samples (\(String(format: "%.1f", seconds / 60)) min), out \(written) samples")
print("echo cancellation: \(mixer.summary)")
print(String(format: "took %.1f s, %.0f× real time", took, seconds / max(took, 0.001)))
