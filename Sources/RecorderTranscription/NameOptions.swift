import Foundation

/// What names a transcript may use (`Transcriber.transcribe(… names:)`).
public struct NameOptions: Sendable {
    /// How the owner wants to be shown (Settings → "Your name"). Empty = as "Me" in the language
    /// of their side ("Я" in Russian, `SpeakerNames.ownerLabel`); others are named either way.
    public var ownerName: String
    /// The local model for other people's names; nil = the owner only.
    public var modelURL: URL?
    public init(ownerName: String, modelURL: URL?) {
        self.ownerName = ownerName
        self.modelURL = modelURL
    }
}
