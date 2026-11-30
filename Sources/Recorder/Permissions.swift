import Foundation
import AppKit
import AVFoundation
import CoreGraphics

/// Recording needs two separate grants:
///  - Microphone (your voice) — AVCaptureDevice.
///  - System audio (everyone else's voice): macOS's "System Audio Recording Only", under which a
///    Core Audio tap records what the Mac plays (`CoreAudioCapture`). "Screen & System Audio
///    Recording" covers it too; that one is asked for only for videos of the screen.
/// Neither is asked for at launch: the setup sheet (`SetupView`) says what each is for and asks
/// on a click, so macOS's own prompts never arrive unexplained.
enum Permissions {
    enum Microphone: String { case allowed, notAsked, denied }

    /// macOS has no call that says it, so this is what the last `SystemAudioCheck` found (or a
    /// recording that heard the Mac's sound), kept between launches.
    enum SystemAudio: String { case allowed, notAsked, denied }

    static var systemAudio: SystemAudio {
        get { UserDefaults.standard.string(forKey: systemAudioKey).flatMap(SystemAudio.init(rawValue:)) ?? .notAsked }
        set {
            if newValue == .notAsked { UserDefaults.standard.removeObject(forKey: systemAudioKey) }
            else { UserDefaults.standard.set(newValue.rawValue, forKey: systemAudioKey) }
        }
    }
    private static let systemAudioKey = "systemAudio"

    static var microphone: Microphone {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .allowed
        case .notDetermined: return .notAsked
        default: return .denied   // denied, or restricted by the Mac's administrator
        }
    }

    static var screenRecordingAuthorized: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// macOS's microphone prompt (shown the first time only); `done` gets the answer on the main actor.
    static func requestMicrophone(_ done: @escaping @MainActor @Sendable (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in done(granted) }
        }
    }

    /// Screen recording — for videos of the screen only (`ScreenPickerView`).
    /// macOS asks about this permission once per app: the first request shows its alert (which
    /// sends the user to System Settings) and puts the app in the list there; later requests show
    /// nothing. So the first click asks, later ones open the pane directly. A grant takes effect
    /// only after the app is restarted — see `screenRecordingSwitchedOn`.
    static var screenRecordingAsked: Bool {
        UserDefaults.standard.bool(forKey: screenRecordingAskedKey)
    }

    static func requestScreenRecording() {
        let asked = screenRecordingAsked
        UserDefaults.standard.set(true, forKey: screenRecordingAskedKey)
        // Also when asked before: a no-op then, but it keeps the app in System Settings' list.
        _ = CGRequestScreenCaptureAccess()
        if asked { openSettings(.screenRecording) }
    }

    /// The launch argument of a copy of the app that only answers "is screen recording allowed?"
    /// with its exit code: 0 — yes (`Launch.main`).
    static let checkArgument = "--check-screen-recording"

    /// Has the permission been switched on in System Settings while this app was running?
    ///
    /// The running app cannot tell: macOS hands out the screen-recording right at launch, and
    /// `screenRecordingAuthorized` goes on answering "no" until the app is restarted. A process
    /// started now gets the answer as it is now — so a copy of the app is started to ask
    /// (`checkArgument`; it exits at once) and its exit code is the answer.
    static func screenRecordingSwitchedOn(_ done: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard let executable = Bundle.main.executableURL else { return }
        let check = Process()
        check.executableURL = executable
        check.arguments = [checkArgument]
        check.terminationHandler = { finished in
            let on = finished.terminationReason == .exit && finished.terminationStatus == 0
            Task { @MainActor in done(on) }
        }
        do {
            try check.run()
        } catch {
            Log.app.error("screen recording check not started: \(error.logCode, privacy: .public)")
        }
    }

    enum Pane: String {
        case microphone = "Privacy_Microphone"
        case screenRecording = "Privacy_ScreenCapture"
    }

    /// System Settings → Privacy & Security, at this permission's list.
    static func openSettings(_ pane: Pane) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)")
        else { return }
        NSWorkspace.shared.open(url)
    }

    private static let screenRecordingAskedKey = "screenRecordingAsked"
}
