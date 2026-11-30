import Foundation
import CryptoKit
import WhisperKit

/// Gets the speaker-names model (Qwen3-4B, 2.5 GB) onto this Mac. It used to ship inside the app,
/// which made the app — and every update of it — 2.3 GB; now the app downloads it once into its own
/// folder, from a pinned revision of the official repository, and uses it only after its sha256 has
/// matched once. Transcripts never wait for it: until it is there they label the owner only
/// (`Transcriber.speakerNames`).
///
/// One run at a time, like `ModelSetup`. The app starts it when the speech model is down (the
/// smaller, more important download goes first) and retries every minute after a failure.
public actor NameModelSetup {
    public enum Phase: Equatable, Sendable {
        /// Not on this Mac yet, and the download hasn't begun (speech recognition comes first).
        case waiting
        /// The share of its bytes on disk, nil if it can't be read.
        case downloading(Double?)
        /// The whole file is here; its sha256 is being checked (a few seconds).
        case verifying
        case ready
        case failed(Failure)
    }

    public enum Failure: Equatable, Sendable {
        /// The disk has less room than the download still needs.
        case noSpace(neededBytes: Int64)
        /// Anything else — in practice no connection; the text is for the log.
        case other(String)
    }

    // The file: Qwen/Qwen3-4B-GGUF (Apache-2.0), GGUF Q4_K_M. The same pin as
    // Scripts/fetch-name-model.sh — change both together.
    static let repo = "Qwen/Qwen3-4B-GGUF"
    static let revision = "bc640142c66e1fdd12af0bd68f40445458f3869b"
    static let fileName = "Qwen3-4B-Q4_K_M.gguf"
    static let bytes: Int64 = 2_497_280_256
    static let pinnedSHA256 = "7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5"

    /// The download's size for the app's text ("2.5 GB").
    public static var downloadSize: String { gigabytes(bytes) }
    public static func gigabytes(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1e9) }

    public static let shared = NameModelSetup()

    private var observer: (@Sendable (Phase) async -> Void)?
    private var running: Task<Phase, Never>?
    private var last: Phase = .waiting
    private var current: Phase
    private let base: URL
    private let paths: Paths

    /// `base`: where models live; nil = the app's own folder. Only the dev CLI passes another one.
    public init(base: URL? = nil) {
        self.base = base ?? ModelStore.base
        paths = base.map(Paths.init) ?? Self.defaultPaths
        current = Self.verifiedFile(paths) != nil ? .ready : .waiting
    }

    // MARK: - Where it lives

    static let defaultPaths = Paths(base: ModelStore.base)

    struct Paths: Sendable {
        /// The model, where the hub library puts it: `<base>/models/Qwen/Qwen3-4B-GGUF/<file>`.
        let file: URL
        /// The mark that this file's sha256 matched once: a hidden file beside it holding the hash.
        /// Hidden, because the hub library, checking a folder without a connection, wants its own
        /// record for every visible file there and fails on one it doesn't know.
        let mark: URL

        init(base: URL) {
            let folder = ModelStore.repositoryFolder(NameModelSetup.repo, in: base)
            file = folder.appending(path: NameModelSetup.fileName)
            mark = folder.appending(path: "." + NameModelSetup.fileName + ".sha256")
        }
    }

    /// The model file, if it is whole and has passed its check. Cheap: a stat and a 64-byte read.
    static func verifiedFile(_ paths: Paths) -> URL? {
        guard size(of: paths.file) == bytes,
              let mark = try? String(contentsOf: paths.mark, encoding: .utf8),
              mark.trimmingCharacters(in: .whitespacesAndNewlines) == pinnedSHA256 else { return nil }
        return paths.file
    }

    /// The model the app (and the dev CLIs) may load right now; nil until it is downloaded and checked.
    public static var installedURL: URL? { verifiedFile(defaultPaths) }

    // MARK: - Running

    /// Who hears every phase (the app's state); gets the current one at once.
    public func observe(_ handler: @escaping @Sendable (Phase) async -> Void) async {
        observer = handler
        await handler(current)
    }

    /// Make sure the model is there: join the run in progress, or start one unless it is ready.
    @discardableResult
    public func run() async -> Phase {
        if last == .ready { return .ready }
        if let running { return await running.value }
        let task = Task { await attempt() }
        running = task
        let result = await task.value
        running = nil
        last = result
        return result
    }

    private func attempt() async -> Phase {
        let started = Date()
        let file = paths.file
        if Self.verifiedFile(paths) != nil { return await finish(.ready) }

        // A whole file without the mark: put there by hand or by the build script, or a download
        // whose check was cut short. Check it; a wrong one goes, and the download starts over.
        if Self.size(of: file) == Self.bytes {
            if await matchesPin(file) { return await finish(markChecked()) }
            Log.transcribe.error("name model: a file of the right size with a wrong sha256 — removed")
            try? FileManager.default.removeItem(at: file)
        }

        let progress = DownloadProgress(base: base, repo: Self.repo, match: Self.fileName, expectedBytes: Self.bytes)
        let onDisk = progress.bytesOnDisk()
        // Room for what is still to come, and half a gigabyte to spare.
        let needed = Self.bytes - onDisk + 500_000_000
        if let free = Self.freeBytes(at: base), free < needed {
            Log.transcribe.error("name model: \(free / 1_000_000) MB free, \(needed / 1_000_000) MB needed")
            return await finish(.failed(.noSpace(neededBytes: needed)))
        }

        await report(.downloading(progress.fraction().map(Self.wholePercent)))
        let watcher = Task {
            var shown = progress.fraction().map(Self.wholePercent)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let share = progress.fraction().map(Self.wholePercent), share < 1, share != shown else { continue }
                shown = share
                await self.report(.downloading(share))
            }
        }
        var problem: String?
        do {
            _ = try await HubApiWrapper(downloadBase: base).snapshot(
                from: HubApiWrapper.Repo(id: Self.repo), revision: Self.revision, matching: [Self.fileName])
        } catch {
            problem = "\(error)"
        }
        // Stopped and finished before the next phase, so a late "99%" can't land after it.
        watcher.cancel()
        await watcher.value
        if let problem {
            Log.transcribe.error("name model not downloaded after \(Int(Date().timeIntervalSince(started)))s: \(problem, privacy: .public)")
            return await finish(.failed(.other(problem)))
        }
        Log.transcribe.notice("name model downloaded in \(Int(Date().timeIntervalSince(started)))s")

        guard await matchesPin(file) else {
            // Not what the pin says: never loaded. Removed, so the next run downloads it again.
            Log.transcribe.error("name model: the download's sha256 is wrong — removed")
            try? FileManager.default.removeItem(at: file)
            return await finish(.failed(.other("sha256 mismatch")))
        }
        return await finish(markChecked())
    }

    /// Hashes the file (off this actor: 2.5 GB take a few seconds) and compares it with the pin.
    private func matchesPin(_ file: URL) async -> Bool {
        await report(.verifying)
        let started = Date()
        let digest = await Task.detached(priority: .utility) { Self.hexSHA256(of: file) }.value
        Log.transcribe.notice("name model hashed in \(Int(Date().timeIntervalSince(started)))s: \(digest == Self.pinnedSHA256 ? "matches" : "does NOT match", privacy: .public)")
        return digest == Self.pinnedSHA256
    }

    /// Leaves the mark of a passed check; without it the file would be hashed again every launch.
    private func markChecked() -> Phase {
        do {
            try Self.pinnedSHA256.write(to: paths.mark, atomically: true, encoding: .utf8)
            return .ready
        } catch {
            Log.transcribe.error("name model: can't write the mark of a passed check: \(String(describing: error), privacy: .public)")
            return .failed(.other("mark: \(error)"))
        }
    }

    private func finish(_ phase: Phase) async -> Phase {
        await report(phase)
        return phase
    }

    private func report(_ phase: Phase) async {
        current = phase
        await observer?(phase)
    }

    // MARK: - Small things

    private static func wholePercent(_ share: Double) -> Double {
        (share * 100).rounded(.down) / 100
    }

    private static func size(of file: URL) -> Int64? {
        (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
    }

    private static func freeBytes(at folder: URL) -> Int64? {
        // The folder may not exist yet; its volume is the one of the nearest folder that does.
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url = url.deletingLastPathComponent()
        }
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    private static func hexSHA256(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
