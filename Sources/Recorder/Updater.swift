import AppKit
import RecorderLogic

/// The app's own updates: it looks at the list of releases on the site, fetches a newer version,
/// checks it, and puts it in place at a moment when nobody is using the app.
///
/// **What is trusted.** The list is signed (`ReleaseFeed`) and names the archive's size and
/// sha256; the app inside must be this app, in the version promised, signed by the signer of the
/// copy that is running, and must start when asked for its version (`UpdateBundle`). Anything
/// short of that is not installed.
///
/// **When it is put in place.** Never while the app is recording, in a call, making a transcript
/// or shown on the screen:
/// - when the app is idle and nobody has touched the Mac for a minute — it restarts without a
///   window, as it starts at login;
/// - when macOS starts the app at login with an update waiting from before;
/// - when asked: "Restart to Update" in Settings and in the tray menu.
/// Nothing is done at quit — quitting stays instant, and a shutdown cannot catch the app in the
/// middle of anything.
///
/// **How.** The new version and the installed one trade places in one step (`BundleSwap`); the
/// installed one becomes the way back. The old version's own program then watches the new one
/// start (`UpdateHelper`): the new version has to say "I started", or the old one is put back and
/// that build is not tried again. So a release that cannot start does not take the app away —
/// the one failure an update could not otherwise undo, because a dead app fetches no fix.
///
/// **What leaves the Mac.** A request for the list and, when there is a newer version, for the
/// archive. Nothing about the user or the recordings; no identifier of the copy.
///
/// Off in a build made from source to be run in place (`AppInfo.isRelease`): it must not replace
/// itself with something from the site.
@MainActor @Observable
final class Updater {
    enum Status: Equatable {
        /// This copy cannot be updated at all.
        case off(Off)
        /// Nothing newer is known (`lastChecked`: when that was last asked).
        case idle
        case checking
        case downloading(version: String)
        /// Fetched and checked; waits to be put in place.
        case ready(version: String, notes: String?)
        case installing(version: String)
        case failed(Failure)
    }

    enum Off: Equatable {
        /// Built from source, to be run from where it was built.
        case notARelease
        /// macOS runs this copy from a temporary place of its own (opened straight from the download).
        case translocated
        /// The folder the app is in cannot be changed by this user.
        case folderLocked
    }

    enum Failure: Equatable {
        /// The list or the archive could not be fetched.
        case noConnection
        /// The list or the update did not pass its checks.
        case notOurs
        /// It could not be put in place.
        case notInstalled
        /// It was put in place, did not start, and the version before it is back.
        case rolledBack(version: String)
    }

    private(set) var status: Status = .idle
    var isOff: Bool { if case .off = status { return true } else { return false } }
    /// When the list was last read successfully.
    private(set) var lastChecked: Date?
    /// Look for updates and install them unasked. Off: only "Check Now" and "Restart to Update".
    var automatic: Bool {
        didSet {
            UserDefaults.standard.set(automatic, forKey: Self.automaticKey)
            Log.update.notice("automatic updates: \(self.automatic ? "on" : "off", privacy: .public)")
            if automatic { checkIfDue() }
        }
    }

    private static let automaticKey = "updateAutomatically"
    private let folder = AppPaths.updates
    private var book = UpdateBook()
    private var working = false
    /// When the list was last asked for, whatever came of it (this launch only).
    private var lastAttempt: Date?
    /// The last look did not reach the site: said in the log once per outage, not every half hour.
    private var offline = false
    private var timer: Timer?
    private var heldForSnapshot = false
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 15 * 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // An update can wait for a connection that isn't in Low Data Mode.
        configuration.allowsConstrainedNetworkAccess = false
        return URLSession(configuration: configuration)
    }()

    init() {
        automatic = (UserDefaults.standard.object(forKey: Self.automaticKey) as? Bool) ?? true
        // Known from the first moment, so Settings never offers a check that cannot happen.
        if let off = Self.whyOff { status = .off(off) }
    }

    // MARK: - Dev knobs (defaults write app.typedup.mac <key> <value>)

    /// `updateListOverride`: another address for the list — a folder (`file://…/releases.txt`) or a
    /// local server. It only moves where the list is read from: the list must still be signed by
    /// a key this copy carries.
    private static var listOverride: URL? {
        UserDefaults.standard.string(forKey: "updateListOverride").flatMap(URL.init(string:))
    }
    private static func seconds(_ key: String, _ standard: TimeInterval) -> TimeInterval {
        (UserDefaults.standard.object(forKey: key) as? Double) ?? standard
    }
    /// `updateCheckEverySeconds`: how often the list is looked at.
    private static var checkEvery: TimeInterval { seconds("updateCheckEverySeconds", 30 * 60) }
    /// `updateRetrySeconds`: how soon a look that failed (no connection, a list that isn't ours) is
    /// tried again. Without this pause a Mac that is offline would ask every 30 s, all day.
    private static var retryAfter: TimeInterval { seconds("updateRetrySeconds", 30 * 60) }
    /// `updateIdleSeconds`: how long nobody must have touched the Mac before an unasked restart.
    private static var idleNeeded: TimeInterval { seconds("updateIdleSeconds", 60) }
    /// `updateFirstCheckSeconds`: the first look at the list after launch.
    private static var firstCheck: TimeInterval { seconds("updateFirstCheckSeconds", 30) }
    /// `updateConfirmSeconds`: how long the new version has to say it started.
    private static var confirmTimeout: TimeInterval { seconds("updateConfirmSeconds", 90) }

    private var list: URL { Self.listOverride ?? AppPaths.releaseList }
    private var myBuild: Int { Int(AppInfo.build) ?? 0 }

    // MARK: - Launch

    /// Once, when the app has launched.
    func start() {
        book = UpdateBook.load(from: folder)
        lastChecked = book.lastChecked
        settleLastInstall()
        if let off = Self.whyOff {
            status = .off(off)
            Log.update.notice("updater off: \(String(describing: off), privacy: .public)")
            return
        }
        Log.update.notice("updater on: \(AppInfo.display, privacy: .public), list at \(self.list.host ?? self.list.scheme ?? "?", privacy: .public)\(Self.listOverride == nil ? "" : " (override)", privacy: .public)")
        if let staged = book.staged, staged.build > myBuild, !book.givenUp.contains(staged.build),
           FileManager.default.fileExists(atPath: folder.appendingPathComponent(staged.bundle).path) {
            status = .ready(version: staged.version, notes: staged.notes)
            // Started by macOS at login with an update waiting: now, before anyone looks.
            if automatic, LoginItem.launchedAtLogin {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.install(reason: "at login", inBackground: true)
                }
            }
        } else if book.staged != nil {
            book.staged = nil
            save()
        }
        sweep()

        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstCheck) { [weak self] in self?.checkIfDue() }
    }

    private static var whyOff: Off? {
        if !AppInfo.isRelease, listOverride == nil { return .notARelease }
        let path = Bundle.main.bundlePath
        if path.contains("/AppTranslocation/") { return .translocated }
        if !FileManager.default.isWritableFile(atPath: (path as NSString).deletingLastPathComponent) { return .folderLocked }
        return nil
    }

    /// What the last install left in the notes.
    private func settleLastInstall() {
        if let pending = book.pending {
            if pending.toBuild == myBuild {
                // This is the new version. It says so once it has really started: the main queue
                // still turning a few seconds after launch. The old version's helper is waiting.
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.confirm(pending) }
            } else {
                // Neither side of that install finished it (the helper was killed before its
                // verdict, or the app was replaced by hand). Whatever runs now is what there is.
                Log.update.error("an update to \(pending.toVersion, privacy: .public) (\(pending.toBuild)) was left unfinished; this is \(AppInfo.display, privacy: .public)")
                book.pending = nil
                save()
            }
        }
        status = resting
    }

    /// What to show when nothing is going on: nothing newer is known — or the last version that
    /// came out did not start here and was undone. That stays on view until a newer one is in:
    /// it is why this copy is behind.
    private var resting: Status {
        if let rolled = book.rolledBack, rolled.build > myBuild { return .failed(.rolledBack(version: rolled.version)) }
        return .idle
    }

    /// The app is quitting the ordinary way. If it is a new version that has not yet said it
    /// started, it says so now: a person who quits it within its first seconds has a working app,
    /// and the helper would otherwise take the quit for a failed start and put the old version back.
    func confirmBeforeQuitting() {
        guard let pending = book.pending, pending.toBuild == myBuild else { return }
        confirm(pending)
    }

    /// The new version has started: tell the helper, and let go of the version before.
    private func confirm(_ pending: UpdateBook.Pending) {
        guard book.pending == pending else { return }   // said already
        FileManager.default.createFile(atPath: UpdateHelper.confirmation(of: pending.toBuild).path, contents: nil)
        Log.update.notice("updated: \(pending.fromVersion, privacy: .public) (\(pending.fromBuild)) → \(pending.toVersion, privacy: .public) (\(pending.toBuild))")
        book.pending = nil
        book.rolledBack = nil
        book.failures = [:]
        save()
        DiagnosticsLog.flush()
        // The helper has seen the mark by then; the old version is not needed any more.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            Self.discard(URL(fileURLWithPath: pending.backup, isDirectory: true))
            self?.sweep()
        }
    }

    /// Removes a version that is no longer needed — only from where this updater puts them: its
    /// own folder, or the hidden folder beside the app that an install across volumes leaves.
    private static func discard(_ bundle: URL) {
        let ours = bundle.path.hasPrefix(AppPaths.updates.path + "/")
            || (bundle.lastPathComponent.hasPrefix(".") && bundle.lastPathComponent.contains("-update-"))
        guard ours else {
            Log.update.error("not removing a previous version outside the updater's folders")
            return
        }
        try? FileManager.default.removeItem(at: bundle)
    }

    /// Clears the updates folder of everything the notes no longer speak of.
    private func sweep() {
        let fm = FileManager.default
        let keep = Set([book.staged.map { String($0.bundle.split(separator: "/").first ?? "") },
                        book.pending.map { URL(fileURLWithPath: $0.backup).deletingLastPathComponent().lastPathComponent },
                        "state.json"].compactMap { $0 })
        for item in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where !keep.contains(item.lastPathComponent) {
            try? fm.removeItem(at: item)
        }
    }

    private func save() {
        do {
            try book.save(to: folder)
        } catch {
            Log.update.error("the updater's notes were not saved: \(error.logCode, privacy: .public)")
        }
    }

    // MARK: - Looking for a newer version

    /// Every 30 s: is it time to look at the list again, and is this a moment to install?
    private func tick() {
        guard !heldForSnapshot else { return }
        checkIfDue()
        installIfNobodyIsAround()
    }

    private func checkIfDue() {
        guard automatic, lastChecked.map({ Date().timeIntervalSince($0) >= Self.checkEvery }) ?? true,
              lastAttempt.map({ Date().timeIntervalSince($0) >= Self.retryAfter }) ?? true else { return }
        check(reason: "due")
    }

    /// "Check Now".
    func checkNow() { check(reason: "asked") }

    private func check(reason: String) {
        if case .off = status { return }
        if case .installing = status { return }
        guard !working, !heldForSnapshot else { return }
        working = true
        lastAttempt = Date()
        let before = status
        if case .ready = status {} else { status = .checking }
        Task {
            defer { working = false }
            var fetching: Release?
            do {
                let (data, response) = try await session.data(from: list)
                try Self.expectFile(response, from: list)
                guard data.count < 1_000_000 else { throw ReleaseFeed.Problem.notSigned }
                let releases = try ReleaseFeed.open(data, trusting: Self.trustedKeys)
                offline = false
                book.lastChecked = Date()
                lastChecked = book.lastChecked
                save()
                let newest = ReleaseFeed.newest(in: releases, after: myBuild,
                                                system: ProcessInfo.processInfo.operatingSystemVersion,
                                                skipping: book.givenUp)
                guard let release = newest else {
                    Log.update.notice("checked (\(reason, privacy: .public)): up to date, \(AppInfo.version, privacy: .public) (\(self.myBuild)); the list has \(releases.count) release(s)")
                    // A version that was waiting and is no longer offered has been withdrawn: it
                    // is not installed. (That is how a bad release is stopped before it spreads.)
                    if let staged = book.staged {
                        Log.update.notice("\(staged.version, privacy: .public) (\(staged.build)) is no longer on the list: not installed")
                        book.staged = nil
                        save()
                        sweep()
                    }
                    status = resting
                    return
                }
                if let staged = book.staged, staged.build == release.build, case .ready = before {
                    status = before
                    return
                }
                fetching = release
                try await fetch(release)
            } catch {
                failed(error, fetching: fetching, before: before)
            }
        }
    }

    private func fetch(_ release: Release) async throws {
        guard let address = ReleaseFeed.address(of: release, listAt: list) else { throw ReleaseFeed.Problem.unreadable("address") }
        status = .downloading(version: release.version)
        Log.update.notice("checked: \(release.version, privacy: .public) (\(release.build)) is out — downloading, \(release.size / 1_000_000) MB")
        let (file, response) = try await session.download(from: address)
        try Self.expectFile(response, from: address)
        let folder = self.folder
        let identifier = Bundle.main.bundleIdentifier ?? AppPaths.bundleID
        let executable = Bundle.main.executableURL?.lastPathComponent ?? "TypedUp"
        let name = AppInfo.name
        let bundle = try await Task.detached(priority: .utility) {
            try Self.prepare(file, release, in: folder, identifier: identifier, executable: executable, name: name)
        }.value
        book.staged = UpdateBook.Staged(version: release.version, build: release.build, notes: release.notes, bundle: bundle)
        book.rolledBack = nil
        save()
        sweep()
        status = .ready(version: release.version, notes: release.notes)
        Log.update.notice("ready: \(release.version, privacy: .public) (\(release.build))")
        DiagnosticsLog.flush()
    }

    private struct NotTheArchive: Error { let what: String }

    /// An error in words fit for the log. The updater's own errors say what failed and carry no
    /// paths; anything else (a file operation) is cut down to its code — its text has the path in it.
    private static func say(_ error: Error) -> String {
        switch error {
        case let error as NotTheArchive: return error.what
        case let error as ReleaseFeed.Problem: return "the list: \(error)"
        case let error as UpdateBundle.Problem: return "\(error)"
        case let error as BundleSwap.Problem: return error.what
        default: return error.logCode
        }
    }

    /// From the downloaded file to a checked bundle waiting in `<build>/new`. Off the main thread:
    /// hashing, unpacking and checking 25 MB take a second or two.
    private nonisolated static func prepare(_ file: URL, _ release: Release, in folder: URL,
                                            identifier: String, executable: String, name: String) throws -> String {
        let fm = FileManager.default
        let work = folder.appendingPathComponent("\(release.build)", isDirectory: true)
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let archive = work.appendingPathComponent("archive.zip")
        try fm.moveItem(at: file, to: archive)
        let size = (try fm.attributesOfItem(atPath: archive.path)[.size] as? Int64) ?? -1
        guard size == release.size else { throw NotTheArchive(what: "\(size) bytes, the list says \(release.size)") }
        guard try ReleaseFeed.hexSHA256(of: archive) == release.sha256.lowercased() else { throw NotTheArchive(what: "sha256 differs") }
        let unpacked = try UpdateBundle.unpack(archive, into: work.appendingPathComponent("unpacked", isDirectory: true))
        // Without ".app" in its name from here on (`BundleSwap`).
        let new = work.appendingPathComponent("new", isDirectory: true)
        try fm.moveItem(at: unpacked, to: new)
        try? fm.removeItem(at: unpacked.deletingLastPathComponent())
        try? fm.removeItem(at: archive)
        try UpdateBundle.check(new, identifier: identifier, version: release.version, build: release.build,
                               signedLike: try UpdateBundle.requirementOfThisProcess())
        try UpdateBundle.probe(new, executable: executable, expecting: "\(name) \(release.version) (\(release.build))")
        return "\(release.build)/new"
    }

    /// A list or an archive really came back — not an error page with a 404 on it.
    private nonisolated static func expectFile(_ response: URLResponse, from address: URL) throws {
        if let http = response as? HTTPURLResponse {
            guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        } else if !address.isFileURL {
            throw URLError(.badServerResponse)
        }
    }

    private static var trustedKeys: [Data] {
        guard let file = Bundle.main.url(forResource: "release-keys", withExtension: "txt"),
              let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return ReleaseFeed.keys(in: text)
    }

    /// What went wrong, for the log and the line in Settings. A connection that failed is tried
    /// again at the next look; a build that fails its checks three times is left alone.
    private func failed(_ error: Error, fetching release: Release?, before: Status) {
        let connection = error is URLError
        if connection {
            if !offline { Log.update.notice("no update check, the site did not answer: \(error.logCode, privacy: .public)") }
            offline = true
        } else {
            Log.update.error("the update did not pass its checks\(release.map { " (\($0.version), \($0.build))" } ?? "", privacy: .public): \(Self.say(error), privacy: .public)")
            if let release {
                book.noteFailure(of: release.build)
                try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(release.build)", isDirectory: true))
                save()
            }
        }
        // A version that is ready stays ready, whatever happened to the look for a newer one.
        if case .ready = before, book.staged != nil { status = before } else { status = .failed(connection ? .noConnection : .notOurs) }
        DiagnosticsLog.flush()
    }

    // MARK: - Putting it in place

    /// Seconds since anyone touched the keyboard, the mouse or the trackpad.
    private static var idleSeconds: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private func installIfNobodyIsAround() {
        guard automatic, case .ready = status, AppState.shared.canRestartUnnoticed,
              Self.idleSeconds >= Self.idleNeeded else { return }
        install(reason: "nobody around", inBackground: true)
    }

    /// "Restart to Update".
    func installNow() {
        guard AppState.shared.canRestartWhenAsked else { return }
        install(reason: "asked", inBackground: false)
    }

    private func install(reason: String, inBackground: Bool) {
        guard case .ready(let version, let notes) = status, let staged = book.staged, !heldForSnapshot else { return }
        let new = folder.appendingPathComponent(staged.bundle, isDirectory: true)
        let identifier = Bundle.main.bundleIdentifier ?? AppPaths.bundleID
        status = .installing(version: staged.version)
        Task {
            // Once more, now: what has waited on the disk is still what was checked. Off the main
            // thread — checking a signature can wait on the system, and macOS says so in the log.
            let problem: Error? = await Task.detached(priority: .userInitiated) {
                do {
                    try UpdateBundle.check(new, identifier: identifier, version: staged.version, build: staged.build,
                                           signedLike: try UpdateBundle.requirementOfThisProcess())
                    return nil
                } catch {
                    return error
                }
            }.value
            if let problem {
                Log.update.error("\(staged.version, privacy: .public) (\(staged.build)) no longer passes its checks — not installed: \(Self.say(problem), privacy: .public)")
                book.staged = nil
                book.noteFailure(of: staged.build)
                save()
                sweep()
                status = .failed(.notOurs)
                return
            }
            // A call may have begun in that moment.
            guard AppState.shared.canRestartWhenAsked else {
                status = .ready(version: version, notes: notes)
                return
            }
            putInPlace(staged, new, reason: reason, inBackground: inBackground)
        }
    }

    private func putInPlace(_ staged: UpdateBook.Staged, _ new: URL, reason: String, inBackground: Bool) {
        let installed = Bundle.main.bundleURL
        let executable = Bundle.main.executableURL?.lastPathComponent ?? "TypedUp"
        let backup: URL
        do {
            backup = try BundleSwap.install(new, over: installed)
        } catch {
            Log.update.error("\(staged.version, privacy: .public) (\(staged.build)) could not be put in place: \(Self.say(error), privacy: .public)")
            book.noteFailure(of: staged.build)
            if book.givenUp.contains(staged.build) { book.staged = nil }
            save()
            sweep()
            status = .failed(.notInstalled)
            return
        }
        // From here the new version is where the app lives, and this process is the old one.
        book.pending = UpdateBook.Pending(fromVersion: AppInfo.version, fromBuild: myBuild, toVersion: staged.version,
                                          toBuild: staged.build, backup: backup.path, since: Date())
        book.staged = nil
        save()
        let helper = Process()
        helper.executableURL = backup.appendingPathComponent("Contents/MacOS/\(executable)")
        helper.arguments = [UpdateHelper.argument, "--pid", "\(getpid())", "--app", installed.path, "--backup", backup.path,
                            "--to-version", staged.version, "--to-build", "\(staged.build)",
                            "--timeout", "\(Self.confirmTimeout)"] + (inBackground ? [LoginItem.backgroundArgument] : [])
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do {
            try helper.run()
        } catch {
            // Nobody to start the new version and watch it: back to how it was.
            Log.update.error("the update helper did not start (\(error.logCode, privacy: .public)): undone")
            try? BundleSwap.exchange(backup, installed)
            book.pending = nil
            book.noteFailure(of: staged.build)
            book.staged = book.givenUp.contains(staged.build) ? nil : staged
            save()
            sweep()
            status = .failed(.notInstalled)
            return
        }
        Log.update.notice("installing \(staged.version, privacy: .public) (\(staged.build)): \(reason, privacy: .public); restarting\(inBackground ? " in the background" : "", privacy: .public)")
        // From the run loop itself, not from inside the task this was called in.
        RunLoop.main.perform { NSApp.terminate(nil) }
    }

    // MARK: - Dev

    /// A dev run holds the state it wants looked at (`SelfTest.runSnapshots`); nothing is fetched
    /// or installed meanwhile.
    func holdForSnapshot(_ status: Status, lastChecked: Date?) {
        heldForSnapshot = true
        self.status = status
        self.lastChecked = lastChecked
    }
}
