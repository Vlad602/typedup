import SwiftUI
import AppKit

/// Translucent "glass" backdrop that blurs whatever is behind the window
/// (`.behindWindow`) — the modern macOS vibrancy look.
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    /// A dev run drawing pictures for the site (`SelfTest.runSiteShots`) draws the window without
    /// it: drawn off the screen, with no desktop behind to blur, the material comes out as a flat
    /// mid-gray no one ever sees; the picture gives the window macOS's plain window colour instead.
    @MainActor static var leftOutOfPictures = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isHidden = Self.leftOutOfPictures
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
    }
}

/// Makes the host window translucent and chromeless so the glass shows through:
/// transparent full-size titlebar, clear background, draggable by its body.
struct WindowConfigurator: NSViewRepresentable {
    /// Default opening width. The window stays user-resizable afterwards.
    var defaultWidth: CGFloat = 396

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = WindowAttachView()
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.isMovableByWindowBackground = true

            // SwiftUI restores the previously-saved frame, which overrides
            // `.defaultSize`. Force the compact width on open (keeps top-left).
            if abs(window.frame.width - defaultWidth) > 1 {
                var frame = window.frame
                frame.size.width = defaultWidth
                window.setFrame(frame, display: true)
            }

            coordinator.observeClose(of: window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    /// Останавливает воспроизведение при закрытии главного окна: приложение живёт
    /// в трее, контролов плеера в меню-баре нет — играющий без UI звук недопустим.
    /// Через `NSWindow.willCloseNotification` (object = конкретное окно), а не
    /// SwiftUI `.onDisappear`, который для переоткрываемого окна ненадёжен.
    final class Coordinator {
        private var token: NSObjectProtocol?

        func observeClose(of window: NSWindow) {
            guard token == nil else { return }
            token = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { _ in
                MainActor.assumeIsolated { AppState.shared.playback.close() }
            }
        }

        deinit {
            if let token { NotificationCenter.default.removeObserver(token) }
        }
    }
}

/// Tells `LoginItem` the moment the main window gets its content — before the window is shown, so a
/// launch at login can keep it from appearing at all.
private final class WindowAttachView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { LoginItem.windowAttached(window) }
    }
}
