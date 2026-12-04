import Foundation
import AVFoundation

/// "Transcribe a file…": the sound of an audio or video file of the person's own, as an `.m4a` (AAC)
/// with one track. That is how a recording made before 2026-10-22 looks, so it plays and is
/// transcribed like one: the voices are told apart on the one track, and nobody in it is "Me".
/// The file is only read. What AVFoundation does not read (mkv, webm, ogg, wma) is refused.
public enum FileImport {
    public enum ImportError: Error {
        /// No sound track in it, or not a file AVFoundation reads.
        case noSound
    }

    /// Writes the sound of `source` to `destination` and returns its length in seconds. Several
    /// sound tracks come out as one. Written in a folder of its own on the same disk and moved into
    /// place when whole, so a half-written file never shows under the recording's name.
    public static func audio(of source: URL, to destination: URL) async throws -> TimeInterval {
        let asset = AVURLAsset(url: source)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty,
              let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw ImportError.noSound
        }
        let files = FileManager.default
        let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: destination.deletingLastPathComponent(), create: true)
        defer { try? files.removeItem(at: work) }
        let whole = work.appendingPathComponent("import.m4a")
        try await export.export(to: whole, as: .m4a)
        let seconds = (try? await AVURLAsset(url: whole).load(.duration).seconds) ?? 0
        guard seconds > 0 else { throw ImportError.noSound }
        try files.moveItem(at: whole, to: destination)
        return seconds
    }
}
