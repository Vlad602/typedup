import Foundation
import CryptoKit

/// One version of the app that the app's own updater can install: an entry of the list of releases.
public struct Release: Codable, Equatable, Sendable {
    /// What people see: "1.0.1".
    public var version: String
    /// `CFBundleVersion`. Grows with every release; the app only ever moves up by it.
    public var build: Int
    /// "2026-11-12".
    public var date: String?
    /// The oldest macOS this version runs on, "15.0"; nil — any.
    public var minimumSystem: String?
    /// The archive with the app: a file name beside the list, or a full address.
    public var file: String
    public var size: Int64
    public var sha256: String
    /// What changed, for people. May be absent.
    public var notes: String?

    public init(version: String, build: Int, date: String? = nil, minimumSystem: String? = nil,
                file: String, size: Int64, sha256: String, notes: String? = nil) {
        self.version = version
        self.build = build
        self.date = date
        self.minimumSystem = minimumSystem
        self.file = file
        self.size = size
        self.sha256 = sha256
        self.notes = notes
    }
}

/// The list of releases that the updater reads from the site, and the signature that makes it ours.
///
/// The file is text: a first line `ed25519:<signature, base64>`, then the list as JSON. One file,
/// so a list and its signature can never be fetched out of step, and readable as it is — "what
/// does the site offer right now" is answered by opening the address.
///
/// The signature covers every byte after the first line break, exactly as written: nothing is
/// put into a "canonical" form first, so there is nothing two versions of the app could do
/// differently. A list changed on the way — by a host, a proxy, anyone holding the site — does
/// not open. The archive is tied to the list by its size and sha256, so whoever cannot sign the
/// list cannot swap the archive either.
///
/// The app trusts the public keys that ship inside it (`Resources/release-keys.txt`); the private
/// half never enters the repository (`Scripts/release-key.sh`).
public enum ReleaseFeed {
    public enum Problem: Error, Equatable, Sendable {
        /// No signature line: not a list of ours at all (an error page, a login page of a Wi-Fi).
        case notSigned
        /// Signed by a key the app does not know, or changed after it was signed.
        case wrongSignature
        /// Ours, but it cannot be read — the text says why.
        case unreadable(String)
    }

    private static let prefix = "ed25519:"
    private struct Body: Codable { var releases: [Release] }

    // MARK: - Making a list (the release command)

    /// The list as it is written into the file, before signing.
    public static func body(_ releases: [Release]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Body(releases: releases)) + Data("\n".utf8)
    }

    /// The file to publish: the signature line, then `body` byte for byte.
    public static func sign(_ body: Data, privateKey: Data) throws -> Data {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey)
        let signature = try key.signature(for: body)
        return Data((prefix + signature.base64EncodedString() + "\n").utf8) + body
    }

    /// A new pair of keys, raw: 32 bytes each.
    public static func newKey() -> (privateKey: Data, publicKey: Data) {
        let key = Curve25519.Signing.PrivateKey()
        return (key.rawRepresentation, key.publicKey.rawRepresentation)
    }

    public static func publicKey(of privateKey: Data) throws -> Data {
        try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey).publicKey.rawRepresentation
    }

    // MARK: - Reading a list (the app)

    /// The releases in a published file, if one of `publicKeys` signed it.
    public static func open(_ file: Data, trusting publicKeys: [Data]) throws -> [Release] {
        guard let lineEnd = file.firstIndex(of: 0x0A),
              let header = String(data: file[file.startIndex..<lineEnd], encoding: .utf8),
              header.hasPrefix(prefix),
              // (A line end rewritten on the way leaves a "\r" here: trimmed, so that such a file is
              // told apart as changed — below — rather than as not ours.)
              let signature = Data(base64Encoded: header.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines))
        else { throw Problem.notSigned }
        let body = Data(file[file.index(after: lineEnd)...])
        let ours = publicKeys.contains { key in
            guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { return false }
            return key.isValidSignature(signature, for: body)
        }
        guard ours else { throw Problem.wrongSignature }
        do {
            return try JSONDecoder().decode(Body.self, from: body).releases
        } catch {
            throw Problem.unreadable("\(error)")
        }
    }

    /// The public keys in the text of `release-keys.txt`: one per line, base64, anything after it
    /// on the line is a note; `#` starts a comment line.
    public static func keys(in text: String) -> [Data] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let word = line.split(separator: " ").first,
                  let key = Data(base64Encoded: String(word)), key.count == 32 else { return nil }
            return key
        }
    }

    /// The release to move to: the newest one above `build` that runs on this macOS and is not
    /// among those that already failed here. Never one at or below `build` — the app does not go
    /// back, whatever the list says.
    public static func newest(in releases: [Release], after build: Int, system: OperatingSystemVersion,
                              skipping failed: Set<Int> = []) -> Release? {
        releases
            .filter { $0.build > build && !failed.contains($0.build) && runs($0.minimumSystem, on: system) }
            .max { $0.build < $1.build }
    }

    /// A minimum that cannot be read counts as "does not run here": a release is never installed
    /// on a guess.
    static func runs(_ minimum: String?, on system: OperatingSystemVersion) -> Bool {
        guard let minimum else { return true }
        let parts = minimum.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.count <= 3, !parts.contains(nil) else { return false }
        let wanted = parts.compactMap { $0 } + Array(repeating: 0, count: 3 - parts.count)
        let have = [system.majorVersion, system.minorVersion, system.patchVersion]
        for (w, h) in zip(wanted, have) where w != h { return h > w }
        return true
    }

    /// Where the archive is: `file` read against the list's own address, so a bare file name means
    /// "beside the list" and the whole site can move without the list being rewritten.
    public static func address(of release: Release, listAt list: URL) -> URL? {
        URL(string: release.file, relativeTo: list)?.absoluteURL
    }

    /// sha256 of a file, as lowercase hex; read in pieces, so an archive is never held in memory whole.
    public static func hexSHA256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let piece = try handle.read(upToCount: 1 << 20), !piece.isEmpty {
            hash.update(data: piece)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
