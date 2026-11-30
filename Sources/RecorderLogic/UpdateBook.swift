import Foundation

/// The updater's notes, kept in a file (`state.json` in the updates folder) because three
/// processes take turns with them: the app that fetches an update and puts it in place, the
/// helper that watches the new version start (the old version's own program, `UpdateHelper`), and
/// the new version that says "I started". Never two of them at once.
public struct UpdateBook: Codable, Equatable, Sendable {
    /// Fetched, unpacked and checked: ready to be put in place.
    public struct Staged: Codable, Equatable, Sendable {
        public var version: String
        public var build: Int
        public var notes: String?
        /// The unpacked bundle, as a path inside the updates folder.
        public var bundle: String

        public init(version: String, build: Int, notes: String?, bundle: String) {
            self.version = version
            self.build = build
            self.notes = notes
            self.bundle = bundle
        }
    }

    /// Put in place; the new version has not yet said that it started.
    public struct Pending: Codable, Equatable, Sendable {
        public var fromVersion: String
        public var fromBuild: Int
        public var toVersion: String
        public var toBuild: Int
        /// Where the version that was installed before is now — the way back.
        public var backup: String
        public var since: Date

        public init(fromVersion: String, fromBuild: Int, toVersion: String, toBuild: Int, backup: String, since: Date) {
            self.fromVersion = fromVersion
            self.fromBuild = fromBuild
            self.toVersion = toVersion
            self.toBuild = toBuild
            self.backup = backup
            self.since = since
        }
    }

    /// The last update that was undone: the new version did not start.
    public struct RolledBack: Codable, Equatable, Sendable {
        public var version: String
        public var build: Int
        public var when: Date
        public var why: String

        public init(version: String, build: Int, when: Date, why: String) {
            self.version = version
            self.build = build
            self.when = when
            self.why = why
        }
    }

    public var staged: Staged?
    public var pending: Pending?
    public var rolledBack: RolledBack?
    /// How many times each build failed on this Mac — to be checked, or to start. Key: the build number.
    public var failures: [String: Int] = [:]
    public var lastChecked: Date?

    public init() {}

    /// Read leniently: notes written by another version of the app may lack a field.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        staged = try fields.decodeIfPresent(Staged.self, forKey: .staged)
        pending = try fields.decodeIfPresent(Pending.self, forKey: .pending)
        rolledBack = try fields.decodeIfPresent(RolledBack.self, forKey: .rolledBack)
        failures = try fields.decodeIfPresent([String: Int].self, forKey: .failures) ?? [:]
        lastChecked = try fields.decodeIfPresent(Date.self, forKey: .lastChecked)
    }

    /// A build that failed this many times is left alone; the next release gets a fresh start.
    /// Three, not one: a file cut short on the way or a site caught in the middle of an upload
    /// looks the same as a bad release, and passes by itself.
    public static let giveUpAfter = 3

    public var givenUp: Set<Int> {
        Set(failures.filter { $0.value >= Self.giveUpAfter }.compactMap { Int($0.key) })
    }

    /// `final`: no point in trying again — the build was put in place and did not start.
    public mutating func noteFailure(of build: Int, final: Bool = false) {
        failures["\(build)"] = final ? Self.giveUpAfter : (failures["\(build)"] ?? 0) + 1
    }

    // MARK: - The file

    private static let fileName = "state.json"

    /// The notes in `folder`; empty if there are none yet or they cannot be read (then the worst
    /// that happens is one more download).
    public static func load(from folder: URL) -> UpdateBook {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)),
              let book = try? decoder.decode(UpdateBook.self, from: data) else { return UpdateBook() }
        return book
    }

    public func save(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }
}
