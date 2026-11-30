import Foundation
import os
import RecorderLogic

/// Unified-log channels, one per area. Read them with:
///
///     log show --last 1h --info --predicate 'subsystem == "app.typedup.mac"'
///
/// Use `.notice` for anything worth reading later: `.info` lines live only in memory and are
/// gone within hours (seen 2026-10-23 — the overnight call's `asr:` line had vanished by
/// morning). `.info` is for chatter nobody needs after the fact.
/// Add `AND category == "transcribe"` to narrow it down to one area.
///
/// Why not `NSLog`: in this app it never reached the system log — 21 call sites and not a
/// single line over two days (checked 2026-10-22), so a problem on someone else's Mac could
/// not be diagnosed at all.
///
/// Privacy: interpolated strings are private by default and that default is kept for
/// anything the user owns — file names, folder paths, recording names. Mark a value
/// `.public` only when it is ours: source ids, language codes, counts, durations, errors.
/// Never log from a realtime audio callback (invariant #7).
enum Log {
    static let subsystem = Bundle.main.bundleIdentifier ?? AppPaths.bundleID

    /// App lifecycle: launch, terminate, crash recovery.
    static let app = Logger(subsystem: subsystem, category: "app")
    /// Meeting detection: a call started / ended and what auto-capture did about it.
    static let detect = Logger(subsystem: subsystem, category: "detect")
    /// The audio recording: start, stop, pause, stream errors, folder rules.
    static let record = Logger(subsystem: subsystem, category: "record")
    /// The optional screen recording.
    static let screen = Logger(subsystem: subsystem, category: "screen")
    /// Transcription: model loading, language decision, diarization, result.
    static let transcribe = Logger(subsystem: subsystem, category: "transcribe")
    /// File operations on saved recordings: rename, export.
    static let store = Logger(subsystem: subsystem, category: "store")
    /// The free trial and the license: where the app stands, what the store said about a key.
    /// Never the key itself.
    static let license = Logger(subsystem: subsystem, category: "license")
    /// The app's own updates: what the list offered, what was fetched, checked, installed, undone.
    static let update = Logger(subsystem: subsystem, category: "update")
}

extension Error {
    /// `domain#code` — always safe to log publicly. The error's full description is NOT:
    /// file errors carry the path, i.e. the recording's name. Log that part as private:
    /// `\(error.logCode, privacy: .public) \(String(describing: error), privacy: .private)`.
    var logCode: String {
        let e = self as NSError
        return "\(e.domain)#\(e.code)"
    }
}
