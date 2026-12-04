import Foundation
import AppKit
import AVFoundation
import UniformTypeIdentifiers
import RecorderLogic

/// Owns the recordings directory, the JSON manifest, and file operations
/// (export / reveal / delete). Pure persistence — no UI state.
final class RecordingsStore {
    let recordingsDirectory: URL
    let transcriptsDirectory: URL
    let videoDirectory: URL
    private let manifestURL: URL

    /// `readOnly` (with another `base` or not): for `Meetings`, which only reads and makes no folders.
    init(base: URL = AppPaths.support, readOnly: Bool = false) {
        let fm = FileManager.default
        recordingsDirectory = base.appendingPathComponent("Recordings", isDirectory: true)
        transcriptsDirectory = base.appendingPathComponent("Transcripts", isDirectory: true)
        videoDirectory = base.appendingPathComponent("Video", isDirectory: true)
        manifestURL = base.appendingPathComponent("recordings.json")
        guard !readOnly else { return }
        try? fm.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: transcriptsDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: videoDirectory, withIntermediateDirectories: true)
    }

    /// Drop an entry from the manifest only when its file is really gone. A
    /// recording in a user folder on a volume that isn't mounted right now MUST
    /// survive: filtering it out would erase its id, name and duration on the next
    /// save, and the audio would be left orphaned with no way back.
    private func stillListable(_ recording: Recording) -> Bool {
        if FileManager.default.fileExists(atPath: fileURL(for: recording).path) { return true }
        // Custom folder that isn't reachable at all → keep, the file is probably fine.
        return recording.folderPath != nil
            && !FileManager.default.fileExists(atPath: directory(for: recording).path)
    }

    /// The folder holding this recording's files: the one pinned at start by a
    /// per-source rule (`Recording.folderPath`), or the default Recordings folder.
    /// Audio, transcript and video of one recording always live together.
    func directory(for recording: Recording) -> URL {
        recording.folderPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? recordingsDirectory
    }

    func fileURL(for recording: Recording) -> URL {
        directory(for: recording).appendingPathComponent(recording.fileName)
    }

    /// `folder: nil` means the default Recordings folder.
    func url(forFileName fileName: String, in folder: URL? = nil) -> URL {
        (folder ?? recordingsDirectory).appendingPathComponent(fileName)
    }

    // MARK: - Transcripts

    /// Transcript file name mirrors the recording: "Meeting ….m4a" → "Meeting ….txt".
    /// Riding on the recording's already-sanitized, collision-free name means the
    /// transcript inherits the same name/uniqueness guarantees as the audio.
    func transcriptFileName(for recording: Recording) -> String {
        (recording.fileName as NSString).deletingPathExtension + ".txt"
    }

    /// Transcripts sit next to their audio: in the recording's own folder when a
    /// per-source rule pinned one, in the shared `Transcripts/` folder otherwise.
    func transcriptDirectory(for recording: Recording) -> URL {
        recording.folderPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? transcriptsDirectory
    }

    func transcriptURL(for recording: Recording) -> URL {
        transcriptDirectory(for: recording).appendingPathComponent(transcriptFileName(for: recording))
    }

    func transcriptExists(for recording: Recording) -> Bool {
        FileManager.default.fileExists(atPath: transcriptURL(for: recording).path)
    }

    /// Best-effort: move the transcript to follow a renamed recording. No-op if the
    /// transcript doesn't exist yet (still being / not yet transcribed).
    func moveTranscript(fromAudioFileName old: String, toAudioFileName new: String, in folder: URL? = nil) {
        let dir = folder ?? transcriptsDirectory
        let src = dir.appendingPathComponent((old as NSString).deletingPathExtension + ".txt")
        let dst = dir.appendingPathComponent((new as NSString).deletingPathExtension + ".txt")
        guard src != dst, FileManager.default.fileExists(atPath: src.path) else { return }
        try? FileManager.default.moveItem(at: src, to: dst)
    }

    @MainActor
    func revealTranscript(_ recording: Recording) {
        let url = transcriptURL(for: recording)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(transcriptDirectory(for: recording))
        }
    }

    /// Open the transcript `.txt` in the default text editor. No-op if not produced yet.
    @MainActor
    func openTranscript(_ recording: Recording) {
        let url = transcriptURL(for: recording)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Video

    /// Video file name mirrors the recording: "Meeting ….m4a" → "Meeting ….mp4".
    /// Riding on the recording's sanitized, collision-free audio name means the
    /// video inherits the same name/uniqueness guarantees as the audio.
    func videoFileName(forAudioFileName audioFileName: String) -> String {
        (audioFileName as NSString).deletingPathExtension + ".mp4"
    }

    /// `folder: nil` means the shared `Video/` folder.
    func videoURL(forFileName fileName: String, in folder: URL? = nil) -> URL {
        (folder ?? videoDirectory).appendingPathComponent(fileName)
    }

    /// Video sits next to its audio: in the recording's own folder when a per-source
    /// rule pinned one, in the shared `Video/` folder otherwise.
    func videoDirectory(for recording: Recording) -> URL {
        recording.folderPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? videoDirectory
    }

    /// On-disk URL of the recording's video, or nil if it has none.
    func videoURL(for recording: Recording) -> URL? {
        guard let name = recording.videoFileName else { return nil }
        return videoDirectory(for: recording).appendingPathComponent(name)
    }

    func videoExists(for recording: Recording) -> Bool {
        guard let url = videoURL(for: recording) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Best-effort: move the video to follow a renamed recording. No-op if the
    /// recording has no video on disk.
    func moveVideo(fromAudioFileName old: String, toAudioFileName new: String, in folder: URL? = nil) {
        let dir = folder ?? videoDirectory
        let src = dir.appendingPathComponent(videoFileName(forAudioFileName: old))
        let dst = dir.appendingPathComponent(videoFileName(forAudioFileName: new))
        guard src != dst, FileManager.default.fileExists(atPath: src.path) else { return }
        try? FileManager.default.moveItem(at: src, to: dst)
    }

    @MainActor
    func revealVideo(_ recording: Recording) {
        if let url = videoURL(for: recording), FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(videoDirectory(for: recording))
        }
    }

    // MARK: - Manifest

    func load() -> [Recording] {
        guard let data = try? Data(contentsOf: manifestURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let list = (try? decoder.decode([Recording].self, from: data)) ?? []
        return list
            .filter { stillListable($0) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    /// Finds `.m4a` files that aren't in the manifest — i.e. recordings interrupted
    /// by a crash/kill before they could be saved — and rebuilds `Recording` entries
    /// for them so they aren't lost.
    ///
    /// The DEFAULT folder is scanned wholesale — it belongs to the app, everything
    /// in it is ours. A per-source folder is NOT scanned: the user can point a rule
    /// at any existing folder of their own audio, and importing those files would
    /// pollute the list and get them transcribed. For a recording outside the
    /// default folder we recover exactly one path — `inFlightPath`, the file the app
    /// was writing when it died (see `SourceFolders.inFlightPath`).
    /// Matching is by full path, not file name — the same name can legitimately
    /// exist in two different folders.
    func recoverOrphans(known: [Recording], inFlightPath: String? = nil) -> [Recording] {
        let knownPaths = Set(known.map { fileURL(for: $0).standardizedFileURL.path })
        var recovered = orphans(in: recordingsDirectory.standardizedFileURL,
                                knownPaths: knownPaths, folderPath: nil)

        // The one interrupted recording that lived in a user folder, if any.
        if let inFlightPath {
            let url = URL(fileURLWithPath: inFlightPath).standardizedFileURL
            let folder = url.deletingLastPathComponent()
            let isDefault = folder == recordingsDirectory.standardizedFileURL
            if !isDefault, !knownPaths.contains(url.path),
               let recording = orphan(at: url, folderPath: folder.path) {
                recovered.append(recording)
            }
        }
        return recovered
    }

    private func orphans(in folder: URL, knownPaths: Set<String>, folderPath: String?) -> [Recording] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey]) else { return [] }

        return urls
            .filter { $0.pathExtension.lowercased() == "m4a" }
            .filter { !knownPaths.contains($0.standardizedFileURL.path) }
            .compactMap { orphan(at: $0, folderPath: folderPath) }
    }

    /// Rebuild a `Recording` for one interrupted file, or nil if it isn't usable.
    private func orphan(at url: URL, folderPath: String?) -> Recording? {
        let keys: Set<URLResourceKey> = [.creationDateKey, .fileSizeKey]
        let values = try? url.resourceValues(forKeys: keys)
        // Skip near-empty files (a crash before the first fragment flushed).
        guard (values?.fileSize ?? 0) > 4096 else { return nil }
        let fileName = url.lastPathComponent
        // Pair a same-named video (interrupted screen recording), if present —
        // in this recording's own folder, which is where its video would be.
        let videoName = videoFileName(forAudioFileName: fileName)
        let videoFolder = folderPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? videoDirectory
        let hasVideo = FileManager.default.fileExists(
            atPath: videoFolder.appendingPathComponent(videoName).path)
        return Recording(
            name: url.deletingPathExtension().lastPathComponent,
            fileName: fileName,
            startedAt: values?.creationDate ?? Date(),
            duration: Self.audioDuration(of: url),
            videoFileName: hasVideo ? videoName : nil,
            folderPath: folderPath)
    }

    private static func audioDuration(of url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return 0 }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    func save(_ recordings: [Recording]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(recordings) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }

    /// Move to Trash (recoverable) rather than deleting permanently. The transcript
    /// and video (if any) are trashed alongside the audio.
    func deleteFile(for recording: Recording) {
        try? FileManager.default.trashItem(at: fileURL(for: recording), resultingItemURL: nil)
        let transcript = transcriptURL(for: recording)
        if FileManager.default.fileExists(atPath: transcript.path) {
            try? FileManager.default.trashItem(at: transcript, resultingItemURL: nil)
        }
        if let video = videoURL(for: recording), FileManager.default.fileExists(atPath: video.path) {
            try? FileManager.default.trashItem(at: video, resultingItemURL: nil)
        }
    }

    /// "Delete old recordings": every file of the recording that exists (video, transcript, audio
    /// last) to the Trash, stopping at the first that does not go. True only when all of them went;
    /// false leaves the entry in the list (`AppState.cleanUpOldRecordings`) — the audio last, so a
    /// stop leaves the recording playable. All lie in one folder (invariant 9): a volume without a
    /// Trash refuses the first, and nothing moves.
    func trashAll(for recording: Recording) -> Bool {
        let files = [videoURL(for: recording), transcriptURL(for: recording), fileURL(for: recording)]
            .compactMap { $0 }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        for file in files {
            guard (try? FileManager.default.trashItem(at: file, resultingItemURL: nil)) != nil else { return false }
        }
        return true
    }

    // MARK: - Naming

    /// "Meeting 2026-06-16, 14.30" — used as both the display name and the audio
    /// file name (`<name>.m4a`). The time uses a dot (not a colon): a colon shows
    /// up as "/" in Finder, so the on-disk name would diverge from the UI — and
    /// since the name is now user-editable, name and file must match exactly.
    /// Suffixes " (2)", " (3)"… on collision.
    /// `folder` is where the file will actually be written (a per-source rule may
    /// point elsewhere than the default) — the on-disk collision check has to look
    /// there. Display names stay unique across ALL recordings regardless of folder.
    func makeName(for date: Date, existingNames: [String], in folder: URL? = nil) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd, HH.mm"
        let base = "Meeting " + formatter.string(from: date)
        return uniqueName(base: base, taken: Set(existingNames.map { $0.lowercased() }),
                          ownFileName: nil, in: folder)
    }

    /// The name of a recording made from a file of the person's own ("Transcribe a file…"): the
    /// file's name, made safe as a typed one is; " (2)", " (3)"… on collision, as `makeName`. In the
    /// default folder: no call app gave this file, so no per-source rule applies.
    func makeName(forImported file: URL, existingNames: [String]) -> String {
        let typed = Self.sanitizeName(file.deletingPathExtension().lastPathComponent)
        return uniqueName(base: typed.isEmpty ? "Recording" : typed,
                          taken: Set(existingNames.map { $0.lowercased() }), ownFileName: nil, in: nil)
    }

    /// Resolve a user-typed rename into a final, collision-free (name, fileName)
    /// pair without touching disk. Returns nil when the name is empty or unchanged.
    /// `otherNames` = names of every *other* recording (case-insensitive collision
    /// check; APFS is case-insensitive by default). The recording's own file is
    /// excluded so a case-only rename ("Standup" → "standup") isn't seen as a clash.
    func resolveRename(_ recording: Recording, to rawName: String,
                       otherNames: [String]) -> (name: String, fileName: String)? {
        let sanitized = Self.sanitizeName(rawName)
        guard !sanitized.isEmpty, sanitized != recording.name else { return nil }
        let base = uniqueName(base: sanitized,
                              taken: Set(otherNames.map { $0.lowercased() }),
                              ownFileName: recording.fileName,
                              in: directory(for: recording))
        return (base, base + ".m4a")
    }

    /// Move the audio file to match a renamed recording. `true` on success (or when
    /// source == destination); `false` on failure (caller then leaves state intact).
    func moveFile(from oldFileName: String, to newFileName: String, in folder: URL? = nil) -> Bool {
        let src = url(forFileName: oldFileName, in: folder)
        let dst = url(forFileName: newFileName, in: folder)
        guard src != dst else { return true }
        do {
            try FileManager.default.moveItem(at: src, to: dst)
            return true
        } catch {
            Log.store.error("rename failed: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .private)")
            return false
        }
    }

    /// Append " (2)", " (3)"… until the name collides with neither another
    /// recording (`taken`, lowercased) nor a stray file on disk. A disk hit on the
    /// recording's own file (`ownFileName`) doesn't count — that's a case-only rename.
    private func uniqueName(base: String, taken: Set<String>, ownFileName: String?,
                            in folder: URL?) -> String {
        let ownPath = ownFileName.map { url(forFileName: $0, in: folder).path.lowercased() }
        func collidesOnDisk(_ candidate: String) -> Bool {
            let target = url(forFileName: candidate + ".m4a", in: folder)
            guard FileManager.default.fileExists(atPath: target.path) else { return false }
            if let ownPath, target.path.lowercased() == ownPath { return false }
            return true
        }
        var candidate = base
        var index = 2
        while taken.contains(candidate.lowercased()) || collidesOnDisk(candidate) {
            candidate = "\(base) (\(index))"
            index += 1
        }
        return candidate
    }

    /// Make a user-typed name safe to use verbatim as a file name (name == file).
    /// Trims, drops a stray ".m4a", maps path-hostile chars ("/" and ":") to "-",
    /// strips leading dots (hidden files), and caps length.
    static func sanitizeName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasSuffix(".m4a") { s = String(s.dropLast(4)) }
        s = String(s.map { ($0 == "/" || $0 == ":") ? "-" : $0 })
        while s.hasPrefix(".") { s.removeFirst() }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > 200 {
            s = String(s.prefix(200)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    @MainActor
    func openFolder() {
        NSWorkspace.shared.open(recordingsDirectory)
    }

    // MARK: - Export / reveal

    @MainActor
    func export(_ recording: Recording) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = recording.name + ".m4a"
        if let type = UTType(filenameExtension: "m4a") { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true

        let source = fileURL(for: recording)
        let complete: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let destination = panel.url else { return }
            try? FileManager.default.removeItem(at: destination)
            do {
                try FileManager.default.copyItem(at: source, to: destination)
            } catch {
                Log.store.error("export failed: \(error.logCode, privacy: .public) \(String(describing: error), privacy: .private)")
            }
        }

        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: complete)
        } else {
            complete(panel.runModal())
        }
    }

    @MainActor
    func reveal(_ recording: Recording) {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL(for: recording)])
    }
}
