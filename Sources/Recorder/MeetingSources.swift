import Foundation

/// A recognizable source of a meeting/call: either a native app (Slack, Zoom, …)
/// or a browser (Chrome, Safari, …) hosting a WebRTC call in a tab. Detection is
/// the same for both — a process family holds an active audio input AND output at
/// once — but `kind` groups them under the two Settings toggles and tunes the
/// start debounce (browsers are noisier, see `MeetingMonitor`).
///
/// Bundle *prefixes*, not exact ids: audio for most of these lives in a helper /
/// utility process (Electron helper, Chromium "Audio Service", WebKit GPU process)
/// whose bundle id extends the app's. Matching the prefix catches the whole family.
struct MeetingSource: Identifiable, Sendable {
    enum Kind: Sendable { case app, browser }

    let id: String              // stable key, e.g. "zoom"
    let name: String            // shown in status text, e.g. "Zoom"
    let bundlePrefixes: [String]
    let kind: Kind
}

enum MeetingSources {
    /// The registry. Order = priority when several are active at once (the first
    /// active one names the status). Bundle ids are confirmed live in Phase 0 — see
    /// PRD/plans/multi-app-meeting-detection.md; adjust here as findings land.
    static let all: [MeetingSource] = [
        // ── Native meeting apps ──────────────────────────────────────────────
        MeetingSource(id: "slack", name: "Slack",
                      bundlePrefixes: ["com.tinyspeck.slackmacgap"], kind: .app),
        MeetingSource(id: "zoom", name: "Zoom",
                      bundlePrefixes: ["us.zoom.xos"], kind: .app),
        MeetingSource(id: "teams", name: "Microsoft Teams",
                      bundlePrefixes: ["com.microsoft.teams"], kind: .app),
        MeetingSource(id: "webex", name: "Webex",
                      bundlePrefixes: ["Cisco-Systems.Spark"], kind: .app),
        MeetingSource(id: "discord", name: "Discord",
                      bundlePrefixes: ["com.hnc.Discord"], kind: .app),
        // Two macOS clients ship under different bundle ids — Telegram Desktop
        // (tdesktop, the telegram.org build; id confirmed live via `diag`) and
        // Telegram for macOS (App Store; id expected, not yet confirmed — a wrong
        // one here means that client is silently never detected). Both map to one
        // source, the way Safari maps its WebKit process.
        MeetingSource(id: "telegram", name: "Telegram",
                      bundlePrefixes: ["com.tdesktop.Telegram", "ru.keepcoder.Telegram"], kind: .app),

        // ── Browsers (Google Meet, Zoom Web, Teams Web, any WebRTC tab) ──────
        // Chromium family renders tab audio in a utility process whose bundle id
        // extends the browser's — the prefix covers it.
        MeetingSource(id: "chrome", name: "Chrome",
                      bundlePrefixes: ["com.google.Chrome"], kind: .browser),
        MeetingSource(id: "edge", name: "Edge",
                      bundlePrefixes: ["com.microsoft.edgemac"], kind: .browser),
        MeetingSource(id: "brave", name: "Brave",
                      bundlePrefixes: ["com.brave.Browser"], kind: .browser),
        MeetingSource(id: "arc", name: "Arc",
                      bundlePrefixes: ["company.thebrowser.Browser"], kind: .browser),
        MeetingSource(id: "opera", name: "Opera",
                      bundlePrefixes: ["com.operasoftware.Opera"], kind: .browser),
        MeetingSource(id: "vivaldi", name: "Vivaldi",
                      bundlePrefixes: ["com.vivaldi.Vivaldi"], kind: .browser),
        MeetingSource(id: "yandex", name: "Yandex",
                      bundlePrefixes: ["ru.yandex.desktop.yandex-browser"], kind: .browser),
        MeetingSource(id: "firefox", name: "Firefox",
                      bundlePrefixes: ["org.mozilla.firefox"], kind: .browser),
        // Safari's media pipeline lives in a shared WebKit GPU process, NOT under
        // com.apple.Safari — match that process too (in+out there ≈ a Safari call).
        MeetingSource(id: "safari", name: "Safari",
                      bundlePrefixes: ["com.apple.Safari", "com.apple.WebKit"], kind: .browser),
    ]

    /// The sources enabled by the two Settings toggles.
    static func enabled(apps: Bool, browsers: Bool) -> [MeetingSource] {
        all.filter { src in
            switch src.kind {
            case .app: return apps
            case .browser: return browsers
            }
        }
    }
}
