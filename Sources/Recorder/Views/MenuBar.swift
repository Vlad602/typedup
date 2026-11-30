import SwiftUI
import AppKit
import RecorderTranscription

/// Tray icons. The recording icon is a non-template NSImage tinted red, so the
/// menu bar renders it in actual red (a SwiftUI `.foregroundStyle(.red)` on a
/// menu-bar symbol is treated as a template and loses the color).
enum MenuBarIcons {
    static let recording = tinted("record.circle.fill", .systemRed, "Recording")
    static let paused = tinted("pause.circle.fill", .systemOrange, "Recording paused")

    private static func tinted(_ symbol: String, _ color: NSColor, _ description: String) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)?
            .withSymbolConfiguration(config)
        image?.isTemplate = false
        return image ?? NSImage()
    }
}

/// Menu shown when the tray icon is clicked.
struct MenuBarContent: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if app.isRecording {
            Text(app.isPaused ? "● Recording paused" : "● Recording")
            if app.isPaused {
                Button("Resume recording") { app.resumeRecording() }
            } else {
                Button("Pause recording") { app.pauseRecording() }
            }
            Button("Stop and save") {
                app.stopRecording(userInitiated: true)
            }
        } else if !app.license.standing.allowsRecording {
            // The free trial is over: instead of a Start that would not start, the two ways out.
            Text(app.statusText)
            Button("Buy \(AppInfo.name)…") { app.license.buy() }
            Button("Enter License Key…") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
                app.license.sheetVisible = true
            }
        } else {
            Text(app.statusText)
            Button("Start recording") { app.startRecording() }
            if case .trial(let days) = app.license.standing {
                Text(LicenseRow.trialTitle(days))
            }
        }

        if let model = speechModelLine ?? nameModelLine {
            Text(model)
        }
        if app.needsPermissions {
            Button("Finish Setup…") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
                app.setupVisible = true
            }
        }

        Divider()

        Button("Open \(AppInfo.name)") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }

        // The tray menu is the app's real entry point — the window is usually closed.
        // Without this, Settings is only reachable by first activating the app and
        // then finding ⌘, / the app's menu, which is a step nobody thinks of.
        SettingsLink {
            Text("Settings…")
        }
        .keyboardShortcut(",", modifiers: .command)

        Divider()

        // A new version is fetched and checked: it installs itself when nobody is around, or here.
        if case .ready(let version, _) = app.updater.status {
            Button("Restart to Update to \(version)") { app.updater.installNow() }
                .disabled(!app.canRestartWhenAsked)
        }

        // Which build is running — the first thing to check after an update.
        Text("\(AppInfo.name) \(AppInfo.display)")

        Button("Quit") {
            NSApplication.shared.terminate(nil)
        }
    }

    /// The names model, once the speech model's line is gone.
    private var nameModelLine: String? {
        guard app.findsNames else { return nil }
        switch app.nameModel {
        case .downloading(let share):
            return share.map { "Downloading names for transcripts — \(Int($0 * 100))%" } ?? "Downloading names for transcripts…"
        case .verifying: return "Checking the names download…"
        case .failed: return "Names for transcripts aren’t downloaded yet"
        case .waiting, .ready: return nil
        }
    }

    /// The speech model while it isn't ready — the menu is where the app is usually looked at.
    private var speechModelLine: String? {
        switch app.speechModel {
        case .downloading(let share):
            return share.map { "Downloading speech recognition — \(Int($0 * 100))%" } ?? "Downloading speech recognition…"
        case .preparing: return "Getting speech recognition ready…"
        case .failed: return "Speech recognition isn’t downloaded yet"
        case .checking, .ready: return nil
        }
    }
}
