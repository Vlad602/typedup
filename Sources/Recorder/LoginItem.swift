import AppKit
import ServiceManagement

/// The app opening by itself when the user logs in (`SMAppService.mainApp`, macOS 13+): without
/// it a restart of the Mac left calls unrecorded until someone remembered to open the app.
///
/// macOS owns the truth: the user can switch the item off in System Settings → General → Login
/// Items at any time. So the state is read back from the system, never stored.
enum LoginItem {
    enum State: Equatable {
        case on
        case off
        /// Registered, but switched off in System Settings → Login Items: only the user can allow it there.
        case needsApproval
        /// macOS runs this copy from a temporary place of its own (an app opened straight from the
        /// download, never moved): a login item made now would point at a path that goes away.
        case unavailable
    }

    static var state: State {
        if isTranslocated { return .unavailable }
        switch SMAppService.mainApp.status {
        case .enabled: return .on
        case .requiresApproval: return .needsApproval
        case .notRegistered, .notFound: return .off
        @unknown default: return .off
        }
    }

    static func set(_ on: Bool) throws {
        if on {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// System Settings → General → Login Items.
    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private static var isTranslocated: Bool {
        Bundle.main.bundlePath.contains("/AppTranslocation/")
    }

    /// The app sits where apps live — the only place a new install gets the item without being asked.
    static var isInApplicationsFolder: Bool {
        let path = Bundle.main.bundlePath
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/")
    }

    // MARK: - Started by macOS at login: no window

    /// True from the moment the launch is recognised as a login launch until the main window has
    /// been kept away once. The window the user opens later is an ordinary one.
    @MainActor private static var keepWindowAway = false
    @MainActor private static weak var mainWindow: NSWindow?
    /// macOS started the app as a login item (as opposed to the user opening it).
    @MainActor private(set) static var launchedAtLogin = false

    /// Call from the app delegate while the launch is being handled (will- and did-finish-launching:
    /// the launch event is current in at least one of them). `needsWindow`: something the user has
    /// to see is waiting — the welcome sheet.
    @MainActor static func noteLaunch(needsWindow: Bool) {
        guard !launchedAtLogin,
              let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEOpenApplication),
              event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
                  == OSType(keyAELaunchedAsLogInItem)
        else { return }
        launchedAtLogin = true
        guard !needsWindow else { return }
        keepWindowAway = true
        // The window may be there already; if not, `windowAttached` catches it.
        if let mainWindow { hide(mainWindow) }
    }

    // MARK: - Started again by the updater while nobody was looking: no window either

    /// The updater restarts the app with this argument when it installs a new version unasked
    /// (`UpdateHelper`): like a launch at login — no window, nothing comes to the front.
    static let backgroundArgument = "--background"
    @MainActor private(set) static var launchedInBackground = false

    /// Call next to `noteLaunch`, with the same `needsWindow`.
    @MainActor static func noteBackgroundLaunch(needsWindow: Bool) {
        guard !launchedInBackground, CommandLine.arguments.contains(backgroundArgument) else { return }
        launchedInBackground = true
        guard !needsWindow else { return }
        keepWindowAway = true
        if let mainWindow { hide(mainWindow) }
    }

    /// The main window's content has just been put into its window (before it is shown).
    @MainActor static func windowAttached(_ window: NSWindow) {
        mainWindow = window
        guard keepWindowAway else { return }
        // Invisible for the moment it takes to close it: closing right here would be undone by
        // the "show" that follows.
        window.alphaValue = 0
        DispatchQueue.main.async { hide(window) }
    }

    @MainActor private static func hide(_ window: NSWindow) {
        guard keepWindowAway else { return }
        keepWindowAway = false
        window.close()
        window.alphaValue = 1
    }
}
