import FluidAudio

/// The recording-scoped speaker state, separate from the reusable CoreML models.
/// The caller must serialize access to the diarizer (Recorder's queue does so).
public enum RecordingSpeakerSession {
    /// Synchronous so a recording cannot suspend midway through its speaker state.
    public static func run<Result>(
        using diarizer: DiarizerManager,
        operation: () throws -> Result
    ) rethrows -> Result {
        // DiarizerManager reuses this database across calls. Speaker identities
        // belong to one recording, not the lifetime of the app. Keep the models.
        diarizer.speakerManager.reset()
        defer { diarizer.speakerManager.reset() }
        return try operation()
    }
}
