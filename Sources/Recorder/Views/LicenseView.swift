import SwiftUI
import RecorderLogic

/// The sheet for a license key: the field to enter it, and where to get one. Over the main
/// window (the status card, the tray menu, a Start pressed after the trial) and over Settings.
struct LicenseView: View {
    @Environment(AppState.self) private var app
    let close: () -> Void
    @State private var key = ""

    var body: some View {
        let license = app.license
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(license.standing == .trialEnded ? "The free trial has ended" : "Enter your license key")
                    .font(.system(.title2, design: .rounded).weight(.bold))
                Text(license.standing == .trialEnded
                     ? "New calls are not recorded until \(AppInfo.name) has a license. What you have recorded stays, with its transcripts."
                     : "Bought \(AppInfo.name)? The key is in the email from the store.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            TextField("License key", text: $key, prompt: Text("XXXXXXXX-XXXXXXXX-XXXXXXXX-XXXXXXXX"))
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .labelsHidden()
                .disabled(license.activating)
                .onSubmit(activate)

            if let problem = license.problem {
                Text(Self.text(for: problem))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("The key is checked with the store once, now. Nothing else is sent, and \(AppInfo.name) never asks again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button("Buy a License…") { license.buy() }
                Spacer(minLength: 0)
                if license.activating {
                    ProgressView().controlSize(.small)
                }
                Button("Cancel") { close() }
                    .keyboardShortcut(.cancelAction)
                Button("Activate") { activate() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(License.tidy(key).isEmpty || license.activating)
            }
            .controlSize(.large)
        }
        .padding(24)
        .frame(width: 460)
        .onAppear { license.forgetProblem() }
        .onChange(of: license.standing) { _, standing in
            if standing == .licensed { close() }
        }
    }

    private func activate() {
        app.license.activate(key)
    }

    static func text(for problem: Licensing.Problem) -> String {
        switch problem {
        case .unknownKey:
            return "The store doesn’t know this key. Check it against the email — it is easiest to copy and paste it whole."
        case .disabled:
            return "This key has been switched off at the store. Write to us if that is a mistake."
        case .refunded:
            return "The purchase behind this key was refunded, so the key no longer works."
        case .noConnection:
            return "The store couldn’t be reached. Check the connection and try again."
        case .unexpected:
            return "The store didn’t give an answer about the key. Try again a little later."
        }
    }
}

/// Where the app stands with its trial and license, in a line with what there is to press — for
/// Settings. Not shown at all in a copy that is not sold.
struct LicenseRow: View {
    @Environment(AppState.self) private var app
    @State private var showsKeyEntry = false

    var body: some View {
        let line = Self.line(app.license.standing, key: app.license.keyShown)
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(line.title)
                Text(line.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if line.buttons {
                Button("Buy…") { app.license.buy() }
                Button("Enter Key…") { showsKeyEntry = true }
            }
        }
        // On the row, not on the form: the form has a sheet of its own (Acknowledgements).
        .sheet(isPresented: $showsKeyEntry) {
            LicenseView { showsKeyEntry = false }
        }
    }

    static func line(_ standing: Standing, key: String?) -> (title: String, detail: String, buttons: Bool) {
        let name = AppInfo.name
        switch standing {
        case .trial(let days):
            return (trialTitle(days),
                    "After it, new calls are not recorded until \(name) has a license. What you have recorded stays.", true)
        case .trialEnded:
            return ("The free trial has ended",
                    "New calls are not recorded. What you have recorded stays, with its transcripts.", true)
        case .licensed:
            return ("Licensed", "Thank you for buying \(name)." + (key.map { " Key \($0)." } ?? ""), false)
        case .notSold:
            return ("No license needed", "This copy of \(name) has no trial and no limits.", false)
        }
    }

    static func trialTitle(_ days: Int) -> String {
        days == 1 ? "Free trial — the last day" : "Free trial — \(days) days left"
    }
}
