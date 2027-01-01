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
                Text(license.standing == .trialEnded ? tr("The free trial has ended") : tr("Enter your license key"))
                    .font(.system(.title2, design: .rounded).weight(.bold))
                Text(license.standing == .trialEnded
                     ? tr("New calls are not recorded until {} has a license. What you have recorded stays, with its transcripts.", AppInfo.name)
                     : tr("Bought {}? The key is in the email from the store.", AppInfo.name))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            TextField(tr("License key"), text: $key, prompt: Text("XXXXXXXX-XXXXXXXX-XXXXXXXX-XXXXXXXX"))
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
                Text(tr("The key is checked with the store once, now. Nothing else is sent, and {} never asks again.", AppInfo.name))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button(tr("Buy a License…")) { license.buy() }
                Spacer(minLength: 0)
                if license.activating {
                    ProgressView().controlSize(.small)
                }
                Button(tr("Cancel")) { close() }
                    .keyboardShortcut(.cancelAction)
                Button(tr("Activate")) { activate() }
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
            return tr("The store doesn’t know this key. Check it against the email. It is easiest to copy and paste it whole.")
        case .disabled:
            return tr("This key has been switched off at the store. Write to us if that is a mistake.")
        case .refunded:
            return tr("The purchase behind this key was refunded, so the key no longer works.")
        case .noConnection:
            return tr("The store couldn’t be reached. Check the connection and try again.")
        case .unexpected:
            return tr("The store didn’t give an answer about the key. Try again a little later.")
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
            LabelWithNote(line.title, note: line.detail)
            Spacer(minLength: Layout.trailingGap)
            if line.buttons {
                Button(tr("Buy…")) { app.license.buy() }
                Button(tr("Enter Key…")) { showsKeyEntry = true }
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
                    tr("After it, new calls are not recorded until {} has a license. What you have recorded stays.", name), true)
        case .trialEnded:
            return (tr("The free trial has ended"),
                    tr("New calls are not recorded. What you have recorded stays, with its transcripts."), true)
        case .licensed:
            return (tr("Licensed"), tr("Thank you for buying {}.", name) + (key.map { " " + tr("Key {}.", $0) } ?? ""), false)
        case .notSold:
            return (tr("No license needed"), tr("This copy of {} has no trial and no limits.", name), false)
        }
    }

    static func trialTitle(_ days: Int) -> String {
        days == 1 ? tr("Free trial: the last day") : tr("Free trial: {} days left", days)
    }
}
