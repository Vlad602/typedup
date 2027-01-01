import SwiftUI
import ScreenCaptureKit
import RecorderLogic

/// In-app picker for choosing what to screen-record — a whole display or a single
/// window. Shows a still preview thumbnail of each target (captured via
/// `SCScreenshotManager`) so the user can confirm they're recording the right thing
/// before it starts. Replaces the system `SCContentSharingPicker` (silent/unreliable).
struct ScreenPickerView: View {
    @Environment(AppState.self) private var app
    let onSelect: (SCContentFilter) -> Void
    let onCancel: () -> Void

    @State private var screens: [PickTarget] = []
    @State private var windows: [PickTarget] = []
    @State private var thumbs: [String: CGImage] = [:]
    @State private var loading = true
    @State private var loadError: String?
    @State private var selectedID: String?
    @State private var selectedFilter: SCContentFilter?
    @State private var zoomedID: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(tr("Record screen")).font(.headline)
                Spacer()
                Button(tr("Cancel")) { onCancel() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)

            Divider()

            Group {
                if loading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !app.screenRecordingAllowed {
                    screenPermission
                        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 28)).foregroundStyle(.secondary)
                        Text(loadError).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    }
                    .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    list
                }
            }

            Divider()

            HStack {
                Text(!app.screenRecordingAllowed ? ""   // nothing to select yet: `screenPermission`
                     : selectedID == nil ? tr("Select a screen or window to preview it")
                                         : tr("Confirm what you're about to record"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button {
                    if let selectedFilter { onSelect(selectedFilter) }
                } label: {
                    Text(tr("Record")).frame(minWidth: 64)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(selectedFilter == nil)
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 540, height: 560)
        // Tooltip-style zoom: an enlarged copy of the hovered preview, floated above
        // everything (via anchor bounds) so it neither shifts layout nor gets clipped by
        // the scroll view. Reads `thumbs` live, so it keeps refreshing too.
        .overlayPreferenceValue(ThumbBoundsKey.self) { anchors in
            GeometryReader { geo in
                if let id = zoomedID, let anchor = anchors[id], let image = thumbs[id] {
                    let r = geo[anchor]
                    let scale: CGFloat = 4   // +300%
                    let fit = min(1.0, min((geo.size.width - 24) / (r.width * scale),
                                           (geo.size.height - 24) / (r.height * scale)))
                    let pw = r.width * scale * fit, ph = r.height * scale * fit
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: pw, height: ph)
                        .background(Color.black)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.3)))
                        .shadow(color: .black.opacity(0.55), radius: 18, y: 8)
                        .position(x: geo.size.width / 2,
                                  y: min(max(r.midY, ph / 2 + 12), geo.size.height - ph / 2 - 12))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
        }
        .task {
            await load()
            await refreshLoop()   // keep previews fresh while the picker is open
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                if !screens.isEmpty {
                    sectionHeader(tr("Screens"))
                    ForEach(screens) { target in row(target) }
                }
                if !windows.isEmpty {
                    sectionHeader(tr("Windows"))
                    ForEach(windows) { target in row(target) }
                }
            }
            .padding(10)
        }
    }

    private func row(_ target: PickTarget) -> some View {
        TargetRow(target: target,
                  thumb: thumbs[target.id],
                  selected: selectedID == target.id,
                  onTap: {
                      selectedID = target.id
                      selectedFilter = target.filter
                  },
                  onZoom: { id in
                      withAnimation(.easeOut(duration: 0.12)) { zoomedID = id }
                  })
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
            .padding(.horizontal, 4).padding(.top, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load() async {
        // Without the permission, asking macOS for the screens would bring its own alert before a
        // word of ours: `screenPermission` says what it is for and asks from its button.
        app.refreshPermissions()
        guard app.screenRecordingAllowed else {
            loading = false
            return
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let ownBundleID = Bundle.main.bundleIdentifier
            screens = content.displays.enumerated().map { index, display in
                PickTarget(id: "d:\(display.displayID)",
                           title: content.displays.count > 1 ? tr("Screen {}", index + 1) : tr("Screen"),
                           subtitle: "\(display.width) × \(display.height)",
                           size: CGSize(width: display.width, height: display.height),
                           filter: SCContentFilter(display: display, excludingApplications: [], exceptingWindows: []))
            }
            windows = content.windows
                .filter { window in
                    guard let title = window.title, !title.isEmpty else { return false }
                    guard window.frame.width > 80, window.frame.height > 80 else { return false }
                    return window.owningApplication?.bundleIdentifier != ownBundleID
                }
                .sorted {
                    let a = $0.owningApplication?.applicationName ?? ""
                    let b = $1.owningApplication?.applicationName ?? ""
                    return a == b ? ($0.title ?? "") < ($1.title ?? "") : a < b
                }
                .map { window in
                    PickTarget(id: "w:\(window.windowID)",
                               title: window.owningApplication?.applicationName ?? tr("Window"),
                               subtitle: window.title ?? "",
                               size: window.frame.size,
                               filter: SCContentFilter(desktopIndependentWindow: window))
                }
            loading = false
        } catch {
            loadError = tr("Couldn't load screens and windows. Close this and try again.")
            loading = false
        }
    }

    /// A video of the screen needs macOS's screen-recording permission; the call's sound does not
    /// (`CoreAudioCapture`), so it is asked for here, not in the welcome sheet. macOS sends the
    /// user to System Settings for it, and the app gets it only after a restart.
    @ViewBuilder private var screenPermission: some View {
        VStack(spacing: 10) {
            Image(systemName: "rectangle.dashed.badge.record").font(.system(size: 28)).foregroundStyle(.secondary)
            Text(tr("A video of the screen needs macOS’s Screen Recording permission. The call’s sound doesn’t."))
                .multilineTextAlignment(.center)
            if app.screenRecordingNeedsRestart {
                Text(tr("Switched on. {} has to restart to use it.", AppInfo.name)
                     + (app.isRecording ? " " + tr("This recording stops there and is saved.") : ""))
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button(tr("Restart {}", AppInfo.name)) { app.restartForScreenRecording() }
                    .buttonStyle(.borderedProminent)
            } else if app.screenRecordingAsked {
                Text(tr("Turn on {} in System Settings → Privacy & Security → Screen & System Audio Recording.", AppInfo.name))
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button(tr("Open Settings…")) { app.requestScreenRecording() }
                // The way out if the check for the switch ever misses it: never a dead end.
                Button(tr("Already on? Restart {}", AppInfo.name)) { app.restartForScreenRecording() }
                    .buttonStyle(.link)
            } else {
                Button(tr("Allow…")) { app.requestScreenRecording() }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .task {
            // The switch is turned in System Settings, with no callback: look every second while
            // this is on the screen (`refreshPermissions` then asks a fresh process about it).
            while !Task.isCancelled {
                app.refreshPermissions()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Refresh previews every couple of seconds while the picker is open. The enclosing
    /// `.task` cancels this when the sheet closes, so no captures run in the background.
    private func refreshLoop() async {
        guard loadError == nil, !(screens.isEmpty && windows.isEmpty) else { return }
        while !Task.isCancelled {
            await captureThumbnails()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Capture a still preview for every target concurrently; fill them in as they arrive.
    private func captureThumbnails() async {
        let targets = screens + windows
        await withTaskGroup(of: (String, CGImage?).self) { group in
            for target in targets {
                group.addTask { (target.id, await captureThumbnail(filter: target.filter, size: target.size)) }
            }
            for await (id, image) in group where image != nil {
                thumbs[id] = image
            }
        }
    }

}

/// One still frame of a filter's content, scaled to a thumbnail (long side ~480 px).
private func captureThumbnail(filter: SCContentFilter, size: CGSize) async -> CGImage? {
    let config = SCStreamConfiguration()
    let aspect = (size.width > 0 && size.height > 0) ? size.width / size.height : 16.0 / 10.0
    let longSide = 480.0
    if aspect >= 1 {
        config.width = Int(longSide)
        config.height = max(1, Int(longSide / aspect))
    } else {
        config.height = Int(longSide)
        config.width = max(1, Int(longSide * aspect))
    }
    config.showsCursor = false
    return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
}

/// One target in the list: preview thumbnail + name, with a selection highlight.
private struct TargetRow: View {
    let target: PickTarget
    let thumb: CGImage?
    let selected: Bool
    let onTap: () -> Void
    let onZoom: (String?) -> Void
    @State private var hoverTask: Task<Void, Never>?

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                thumbnail
                    .anchorPreference(key: ThumbBoundsKey.self, value: .bounds) { [target.id: $0] }
                    .onHover { hovering in
                        hoverTask?.cancel()
                        if hovering {
                            hoverTask = Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(200))
                                if !Task.isCancelled { onZoom(target.id) }
                            }
                        } else {
                            onZoom(nil)
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.title).fontWeight(.medium).lineLimit(1)
                    if !target.subtitle.isEmpty {
                        Text(target.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
            }
            .padding(8)
            .background(selected ? Color.accentColor.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var thumbnail: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.black.opacity(0.25))
            if let thumb {
                Image(decorative: thumb, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(2)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 128, height: 80)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

private struct ThumbBoundsKey: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

private struct PickTarget: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let size: CGSize
    let filter: SCContentFilter
}
