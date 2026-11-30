import AppKit
import AVFoundation
import Accelerate
import CoreGraphics

/// Dev hook, `--system-audio-trial REPORT [--wait SECONDS]`: what this program does with each
/// answer to macOS's question about system audio — allowed, "Don't Allow", and switched on later
/// in System Settings while it runs. `Scripts/system-audio-check.sh` runs it in a copy of the app
/// under another system name ("Typed Up Check", app.typedup.check): to macOS a program that has
/// never been allowed anything, like on the Mac of someone who has just downloaded Typed Up — and
/// Typed Up's own answer is never touched. It runs before anything of the app is up: no settings,
/// no data folder, no call detection, no microphone.
///
/// Until both say "allowed", or SECONDS (default 180) are over, every few seconds:
///  1. `SystemAudioCheck.run()` — what the welcome sheet's "System Audio" row goes by;
///  2. a recording's own capture (`CoreAudioCapture`, without the microphone) for 4 s — what a call
///     would get: how much system audio, how loud, or how it failed. The script plays a tone
///     nobody hears with afplay meanwhile: another program's sound.
/// Every step goes into REPORT at once; the last line starts with "RESULT:".
enum SystemAudioTrial {
    static let argument = "--system-audio-trial"

    static func runIfAsked() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: argument), index + 1 < arguments.count else { return }
        let report = Report(path: arguments[index + 1])
        let wait = arguments.firstIndex(of: "--wait").flatMap { $0 + 1 < arguments.count ? Double(arguments[$0 + 1]) : nil } ?? 180
        // An app without a window: macOS's question comes from the system, not from a window of ours.
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        Thread.detachNewThread { exit(run(report, wait: max(10, wait))) }
        application.run()
    }

    private static func run(_ report: Report, wait: TimeInterval) -> Int32 {
        let started = Date()
        report.line("\(AppInfo.name) (\(Bundle.main.bundleIdentifier ?? "?")), build \(AppInfo.display), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        report.line("screen recording: \(CGPreflightScreenCaptureAccess() ? "allowed" : "not allowed") — system audio must not need it")
        report.line("the check, as the welcome sheet runs it: if macOS asks now, answer at the Mac")

        var first: Bool?
        var allowedAfter: TimeInterval?
        var previous = ""
        var round = 0
        while Date().timeIntervalSince(started) < wait {
            round += 1
            let check = SystemAudioCheck.run()
            let verdict = check.verdict.rawValue
            let asked = check.waited >= 1 ? String(format: "macOS asked (%.0f s)", check.waited) : "macOS did not ask"
            if first == nil { first = check.allowed }
            // Every change, and one line in six in between.
            if verdict != previous || round % 6 == 0 {
                report.line(String(format: "%4.0f s  check: %@, %@ — %@", Date().timeIntervalSince(started), verdict, asked, check.detail))
            }
            if verdict != previous {
                report.line("        a recording's capture, 4 s: \(capture(seconds: 4))")
            }
            previous = verdict
            if check.allowed {
                if first == false { allowedAfter = Date().timeIntervalSince(started) }
                break
            }
            Thread.sleep(forTimeInterval: 3)
        }

        if first == true {
            report.line("RESULT: allowed — system audio is recorded right after the answer")
            return 0
        }
        if let allowedAfter {
            report.line(String(format: "RESULT: refused, then allowed %.0f s in — switched on in System Settings, it works without a restart", allowedAfter))
            return 0
        }
        report.line(String(format: "RESULT: refused — and still not allowed after %.0f s in the same process", Date().timeIntervalSince(started)))
        return 1
    }

    /// What a call would get right now: the capture a recording uses, counted and thrown away.
    private static func capture(seconds: TimeInterval) -> String {
        let sink = Counter()
        let capture = CoreAudioCapture(microphoneDeviceID: nil, withMicrophone: false)
        do { try capture.start(sink) } catch {
            capture.stop()
            return "did not start — \(error)"
        }
        Thread.sleep(forTimeInterval: seconds)
        capture.stop()
        let (frames, peak, failures) = sink.take()
        let level = peak > 0 ? String(format: "loudest %.0f dB", 20 * log10(peak)) : "exact zeros"
        let failed = failures.isEmpty ? "" : "; failed: " + failures.joined(separator: " | ")
        return String(format: "%.1f s of system audio, %@%@", Double(frames) / 48_000, level, failed)
    }

    private final class Counter: CaptureSink, @unchecked Sendable {
        private let lock = NSLock()
        private var frames = 0
        private var peak: Float = 0
        private var failures: [String] = []

        func captured(_ buffer: AVAudioPCMBuffer, startTime: Double, from stream: CallStream) {
            guard stream == .system, let data = buffer.floatChannelData else { return }
            var top: Float = 0
            // Interleaved: one buffer holds every channel.
            let samples = Int(buffer.frameLength) * (buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1)
            vDSP_maxmgv(data[0], 1, &top, vDSP_Length(samples))
            lock.lock(); frames += Int(buffer.frameLength); peak = max(peak, top); lock.unlock()
        }

        func captureFailed(_ reason: String) {
            lock.lock(); failures.append(reason); lock.unlock()
        }

        func take() -> (frames: Int, peak: Float, failures: [String]) {
            lock.lock(); defer { lock.unlock() }
            return (frames, peak, failures)
        }
    }

    /// Lines with the time of day (to be matched with macOS's own log): into the file at once —
    /// the script shows them as they come — and to stdout.
    private final class Report: @unchecked Sendable {
        private let file: FileHandle?
        private let clock: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            return formatter
        }()

        init(path: String) {
            FileManager.default.createFile(atPath: path, contents: nil)
            file = FileHandle(forWritingAtPath: path)
        }

        func line(_ text: String) {
            let data = Data("\(clock.string(from: Date()))  \(text)\n".utf8)
            file?.write(data)
            FileHandle.standardOutput.write(data)
        }
    }
}
