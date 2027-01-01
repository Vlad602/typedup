import SwiftUI
import RecorderLogic

/// The licenses of what the app is built on, one text file per component in the bundle's
/// `Licenses` folder — `Scripts/build-app.sh` puts them there: the libraries linked into the binary
/// and the models the app downloads. The file's name is the component's name in the list.
enum Licenses {
    struct Component: Identifiable, Hashable {
        let name: String
        let file: URL
        var id: String { name }
    }

    static let all: [Component] = {
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("Licenses", isDirectory: true),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return [] }
        return files
            .filter { $0.pathExtension == "txt" }
            .map { Component(name: $0.deletingPathExtension().lastPathComponent, file: $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }()

    static func text(of component: Component) -> String {
        (try? String(contentsOf: component.file, encoding: .utf8)) ?? tr("The license text is missing from this copy of the app.")
    }
}

/// "Acknowledgements" (Settings): the list of components on the left, the chosen one's license on
/// the right.
struct LicensesView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Licenses.Component? = Licenses.all.first

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.space4) {
            VStack(alignment: .leading, spacing: Layout.space2) {
                Text(tr("Acknowledgements"))
                    .font(.title2.weight(.semibold))
                Text(tr("{} is built on other people’s work: the libraries inside the app and the models it downloads. Their licenses:", AppInfo.name))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 0) {
                List(Licenses.all, selection: $selected) { component in
                    Text(component.name).tag(component)
                }
                .frame(width: 200)
                Divider()
                ScrollView {
                    Text(selected.map(Licenses.text(of:)) ?? "")
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Layout.space3)
                }
                // A new text starts at its top, not where the previous one was scrolled to.
                .id(selected)
            }
            .frame(height: 380)
            .clipShape(RoundedRectangle(cornerRadius: Layout.controlRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Layout.controlRadius, style: .continuous).strokeBorder(.separator))

            HStack {
                Spacer()
                Button(tr("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
        }
        .padding(Layout.margin)
        // Wide enough for a license laid out in 80 columns not to be re-wrapped.
        .frame(width: 820)
    }
}
