import AppKit
import RecorderLogic

/// The free trial and the license, for the rest of the app: what it may do today (`standing`),
/// and the one thing that goes over the network — a key, checked with the store once, when it
/// is entered.
///
/// - A copy that is not sold (a build from source, or a release made before the store existed)
///   has no trial and no limits, and none of this shows.
/// - The trial starts at the first launch of a copy that is sold and lasts `Store.trialDays`.
/// - After it, new calls are not recorded until a key is entered. Nothing else stops: what is
///   recorded stays, plays and is transcribed.
/// - A key is sent to the store's own address with the product's id — nothing else — and the
///   store's answer is kept as "licensed" in the app's settings, sealed (`LicenseRecord`). It is
///   never asked again, so the app works offline for good once it is licensed.
@MainActor @Observable
final class Licensing {
    /// Why the last key entered was not taken.
    enum Problem: Equatable {
        case unknownKey
        case disabled
        case refunded
        /// The store could not be reached.
        case noConnection
        /// The store answered something that is not about the key.
        case unexpected
    }

    private(set) var standing: Standing = .notSold
    /// A key is being checked with the store.
    private(set) var activating = false
    private(set) var problem: Problem?
    /// The key in use, by its last characters — to tell which purchase it is.
    private(set) var keyShown: String?
    /// The key-entry sheet over the main window (the status card, the tray menu).
    var sheetVisible = false
    /// Called when a key has just been taken: a call may be going on unrecorded.
    var onLicensed: (() -> Void)?

    private static let recordKey = "license"
    private var timer: Timer?
    private var heldForSnapshot = false
    /// The standing has been written to the log at least once (after that — only its changes).
    private var saidOnce = false
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    init() {
        refresh()
    }

    // MARK: - What is sold, and the dev knobs

    /// The knobs below work only where the app is not really sold: a build from source and a
    /// test release (`Scripts/release.sh --test`). A real release ignores them — one of them
    /// names the address that says "this key is good".
    private static var knobs: Bool { !AppInfo.isRelease || AppInfo.isTestRelease }
    private static func knob(_ key: String) -> String? {
        knobs ? UserDefaults.standard.string(forKey: key) : nil
    }

    /// The product this copy is sold as, or nil — not sold. A build from source is never sold:
    /// it belongs to whoever builds it. `licenseTestProduct` (a knob) makes it behave as sold.
    private static var product: String? {
        if AppInfo.isRelease, let id = Store.productID { return id }
        return knob("licenseTestProduct")
    }
    /// `licenseVerifyOverride` (a knob): another address to check keys with — a local stand-in for the store.
    private static var verifyAddress: URL {
        knob("licenseVerifyOverride").flatMap(URL.init(string:)) ?? Store.verifyAddress
    }
    /// `licenseTrialSeconds` (a knob): a trial of another length.
    private static var trial: TimeInterval {
        let whole = TimeInterval(Store.trialDays) * 86_400
        return knobs ? (UserDefaults.standard.object(forKey: "licenseTrialSeconds") as? Double) ?? whole : whole
    }

    /// Whether the store is set up for this copy at all — for `TypedUp --store`.
    static var storeLine: String {
        product.map { "store: gumroad, product \($0)" } ?? "store: none (this copy has no trial and no limits)"
    }

    // MARK: - The record

    private func load() -> LicenseRecord? {
        guard let data = UserDefaults.standard.data(forKey: Self.recordKey) else { return nil }
        // Something is stored but cannot be read: not a new install — a record made to count as ended.
        return (try? JSONDecoder().decode(LicenseRecord.self, from: data)) ?? LicenseRecord(seal: "unreadable")
    }

    private func save(_ record: LicenseRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        UserDefaults.standard.set(data, forKey: Self.recordKey)
    }

    // MARK: - Where the app stands

    /// Once, at launch: keep the standing fresh while the app runs (a trial ends at some hour).
    func start() {
        let timer = Timer(timeInterval: 600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Looks at the clock and the record again. Cheap; called at launch, every ten minutes and
    /// before a recording starts.
    func refresh(now: Date = Date()) {
        guard !heldForSnapshot else { return }
        guard Self.product != nil else {
            set(.notSold, key: nil)
            return
        }
        let before = load()
        let record = License.seen(before, now: now)
        if record != before { save(record) }
        set(License.standing(of: record, now: now, trial: Self.trial), key: record.key)
    }

    private func set(_ new: Standing, key: String?) {
        keyShown = key.map(License.masked)
        guard new != standing || !saidOnce else { return }
        saidOnce = true
        standing = new
        switch new {
        case .notSold: Log.license.notice("license: not sold in this copy — no trial, no limits")
        case .trial(let days): Log.license.notice("license: free trial, \(days) day(s) left")
        case .trialEnded: Log.license.notice("license: the free trial has ended — new calls are not recorded")
        case .licensed: Log.license.notice("license: licensed")
        }
    }

    // MARK: - Buying and entering a key

    func buy() {
        NSWorkspace.shared.open(Store.buyPage)
    }

    /// Checks what was typed with the store and, if the store confirms it, keeps it.
    func activate(_ typed: String) {
        let key = License.tidy(typed)
        guard !key.isEmpty, key.count <= 100, let product = Self.product, !activating else { return }
        activating = true
        problem = nil
        Task {
            defer { activating = false }
            let verdict: StoreCheck.Verdict
            do {
                let request = StoreCheck.request(productID: product, key: key, address: Self.verifyAddress)
                let (data, response) = try await session.data(for: request)
                verdict = StoreCheck.verdict(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data)
            } catch {
                Log.license.notice("license: the store was not reached: \(error.logCode, privacy: .public)")
                problem = .noConnection
                return
            }
            switch verdict {
            case .valid:
                save(License.activated(load(), key: key, now: Date()))
                Log.license.notice("license: the store confirmed the key")
                refresh()
                sheetVisible = false
                onLicensed?()
            case .unknownKey:
                Log.license.notice("license: the store does not know that key")
                problem = .unknownKey
            case .disabled:
                Log.license.notice("license: that key is switched off at the store")
                problem = .disabled
            case .refunded:
                Log.license.notice("license: that purchase was refunded or charged back")
                problem = .refunded
            case .unexpected(let what):
                Log.license.error("license: the store's answer was not about the key: \(what, privacy: .public)")
                problem = .unexpected
            }
            DiagnosticsLog.flush()
        }
    }

    /// The sheet is opened anew: what was wrong with the last key is not shown again.
    func forgetProblem() {
        problem = nil
    }

    // MARK: - Dev

    /// A dev run holds the state it wants looked at (`SelfTest.runSnapshots`).
    func holdForSnapshot(_ standing: Standing, key: String? = nil, problem: Problem? = nil) {
        heldForSnapshot = true
        self.standing = standing
        self.keyShown = key.map(License.masked)
        self.problem = problem
    }
}
