import Foundation

/// Live transcription state for a recording. NOT persisted directly — it's derived
/// at runtime from the transcript file on disk plus the in-flight queue. `queued`
/// and `running` are transient (only meaningful while the app is open).
enum TranscriptStatus: Equatable, Sendable {
    case none           // no transcript, not queued
    case queued         // waiting in the serial queue
    case running        // ASR + diarization in progress
    case done           // transcript .txt written
    case failed(String) // last attempt failed
}

/// One saved recording. Persisted in `recordings.json`; the audio lives as
/// `<fileName>` inside the default Recordings directory — or inside `folderPath`
/// when a per-source folder rule was in effect at start (see `SourceFolders`).
struct Recording: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var fileName: String
    let startedAt: Date
    var duration: TimeInterval

    /// Persisted hint that a transcript was produced (cheap fast-path for the UI
    /// at launch). The transcript `.txt` on disk is the authoritative source.
    /// Optional with a default so legacy manifests without this key still decode.
    var transcribedAt: Date?

    /// File name of the screen recording in the `Video/` folder ("<name>.mp4"),
    /// or nil if this recording has no video. Authoritative for "has video" and
    /// kept in lockstep with `fileName` on rename. Optional with a default so
    /// legacy manifests without this key still decode.
    var videoFileName: String?

    /// Absolute path of the folder holding this recording's files (audio, transcript
    /// and video all sit together there), or nil for the default `Recordings` folder.
    /// Set once at recording start from the per-source rules (`SourceFolders`) and
    /// then fixed: editing a rule later never moves files already on disk.
    /// Optional with a default so legacy manifests without this key still decode.
    var folderPath: String?

    /// True: made while "Transcribe automatically" was off, waits for "Transcribe" in its row (the
    /// launch's backfill passes it over, the switch on or off). False: "Transcribe" was clicked, so
    /// the backfill takes it even with the switch off (a quit before its turn loses nothing).
    /// Nil (older manifests, made with the switch on): follows the switch.
    var transcribeWhenAsked: Bool?

    init(id: UUID = UUID(), name: String, fileName: String, startedAt: Date,
         duration: TimeInterval, transcribedAt: Date? = nil, videoFileName: String? = nil,
         folderPath: String? = nil, transcribeWhenAsked: Bool? = nil) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.startedAt = startedAt
        self.duration = duration
        self.transcribedAt = transcribedAt
        self.videoFileName = videoFileName
        self.folderPath = folderPath
        self.transcribeWhenAsked = transcribeWhenAsked
    }
}
