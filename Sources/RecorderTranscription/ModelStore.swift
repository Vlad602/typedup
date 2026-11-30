import Foundation
import WhisperKit
import RecorderLogic

/// Where the app keeps the models it downloads: `~/Library/Application Support/Typed Up` — the hub
/// library adds `models/<owner>/<repository>/` itself.
///
/// NOT the hub library's own default, `~/Documents/huggingface`, where Whisper lived until
/// 2026-11-10. macOS guards the Documents folder with a permission of its own, so a new user got a
/// third system prompt at first launch, unexplained ("Recorder would like to access files in your
/// Documents folder"), and refusing it left the app without a speech model for good. With Documents
/// kept in iCloud, the 626 MB went there too.
public enum ModelStore {
    public static let base = AppPaths.support

    static let whisperRepository = "argmaxinc/whisperkit-coreml"
    /// The tokenizer WhisperKit fetches for a large-v3 model (`TranscriptionConfig.whisperModel`).
    static let tokenizerRepository = "openai/whisper-large-v3"

    static func repositoryFolder(_ repository: String, in base: URL) -> URL {
        HubApiWrapper(downloadBase: base).localRepoLocation(HubApiWrapper.Repo(id: repository))
    }

    /// This variant's folder in a base, if a download has put anything there
    /// ("openai_whisper-<variant>": the hub's name for it, found the way WhisperKit finds it).
    static func whisperFolder(variant: String, in base: URL) -> URL? {
        let repository = repositoryFolder(whisperRepository, in: base)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: repository.path)) ?? []
        return names.first { $0.hasSuffix(variant) }.map { repository.appending(path: $0, directoryHint: .isDirectory) }
    }

    // MARK: - Out of the Documents folder, once

    private static let movedKey = "modelsMovedOutOfDocuments"

    /// One time per install, in the app only: if an earlier version left Whisper in
    /// `~/Documents/huggingface`, move it here — the variant's folder, the hub library's records of
    /// it (so nothing is downloaded again) and the tokenizer — and take the emptied folders away.
    ///
    /// Looks into Documents only on an install that has recorded before (its manifest is there): on
    /// a new one there is nothing to move, and looking is what would raise the system prompt.
    /// Whatever happens, it is not tried again: a failed move just means one more download.
    static func moveOutOfDocumentsOnce(variant: String) {
        let defaults = UserDefaults.standard
        guard Bundle.main.bundleIdentifier != nil,          // not the dev CLIs: they'd ask as the terminal
              !defaults.bool(forKey: movedKey) else { return }
        defaults.set(true, forKey: movedKey)

        let fm = FileManager.default
        guard fm.fileExists(atPath: base.appending(path: "recordings.json").path),
              whisperFolder(variant: variant, in: base) == nil,
              let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        moveWhisper(variant: variant, from: documents.appending(path: "huggingface", directoryHint: .isDirectory),
                    into: base)
    }

    /// The move itself, from one hub folder to another; the dev CLI tries it on copies
    /// (`model-setup-test --move-from`). False if there was nothing to move or the model's folder
    /// could not be moved.
    @discardableResult
    public static func moveWhisper(from old: URL, into base: URL) -> Bool {
        moveWhisper(variant: TranscriptionConfig.whisperModel, from: old, into: base)
    }

    @discardableResult
    static func moveWhisper(variant: String, from old: URL, into base: URL) -> Bool {
        guard let oldFolder = whisperFolder(variant: variant, in: old) else { return false }

        let name = oldFolder.lastPathComponent
        let oldRepository = repositoryFolder(whisperRepository, in: old)
        let newRepository = repositoryFolder(whisperRepository, in: base)
        let records = ".cache/huggingface/download"
        do {
            // Something already stands where the model would go: leave both as they are.
            guard try move(oldFolder, to: newRepository.appending(path: name)) else { return false }
            // The records are worth having, not worth failing over: without them the hub library
            // checks the big files by hash and fetches the small ones again.
            _ = try? move(oldRepository.appending(path: records).appending(path: name),
                          to: newRepository.appending(path: records).appending(path: name))
            _ = try? move(repositoryFolder(tokenizerRepository, in: old), to: repositoryFolder(tokenizerRepository, in: base))
            Log.transcribe.notice("speech model moved out of the Documents folder into the app's own")
        } catch {
            Log.transcribe.error("speech model stays in the Documents folder, a new copy will be downloaded: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .private)")
            return false
        }
        // Leave Documents as it was before the app: drop the folders this emptied, deepest first.
        var folder = oldRepository.appending(path: records)
        while folder.path.hasPrefix(old.path) {
            guard removeIfEmpty(folder) else { break }
            folder = folder.deletingLastPathComponent()
        }
        for leftover in [repositoryFolder(tokenizerRepository, in: old).deletingLastPathComponent(),
                         old.appending(path: "models"), old] {
            _ = removeIfEmpty(leftover)
        }
        return true
    }

    /// False if there is nothing to move or the place is taken; throws if the move itself fails.
    private static func move(_ source: URL, to destination: URL) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path), !fm.fileExists(atPath: destination.path) else { return false }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: source, to: destination)
        return true
    }

    /// Removes a folder holding nothing (Finder's `.DS_Store` doesn't count); false if it has to stay.
    private static func removeIfEmpty(_ folder: URL) -> Bool {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: folder.path),
              contents.allSatisfy({ $0 == ".DS_Store" }) else { return false }
        return (try? fm.removeItem(at: folder)) != nil
    }
}

private extension Error {
    /// "domain#code" — enough to tell what failed, without the path (a user name sits in it).
    var logCode: String {
        let error = self as NSError
        return "\(error.domain)#\(error.code)"
    }
}
