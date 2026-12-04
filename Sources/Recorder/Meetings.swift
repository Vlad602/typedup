import Foundation

/// The recordings for other programs and for a terminal: `TypedUp --mcp` (a local MCP server on
/// stdin and stdout: Claude, Cursor) and `TypedUp --meetings list | text <id> | search <words>`.
/// Lists the meetings, gives a transcript, searches the transcripts. Reads only (never writes the
/// list of recordings or a setting), asks no network, brings up nothing of the app.
/// Windows does the same in `windows/core/src/meetings.rs`: the tools' names, schemas and texts are
/// the same there, change them in both (`Scripts/meetings-test.py` holds the two together).
///
/// The other side of `--mcp` is a language model: it names a meeting only by an id the listing gave,
/// and nothing it sends is ever opened as a path.
struct Meetings {
    static let mcpArgument = "--mcp"
    static let meetingsArgument = "--meetings"
    static let usage = "Usage: --mcp | --meetings list | --meetings text <id> | --meetings search <words>"
    static let listLimit = (default: 20, max: 200)
    static let searchLimit = (default: 20, max: 100)

    /// The app's own list of recordings (names as renamed, a folder per recording), read as the app reads it.
    let store: RecordingsStore

    /// What a tool says, and whether it is an error.
    typealias Said = (text: String, isError: Bool)

    /// Does the job and exits, if this process was started for it: the first argument is the mode.
    /// The first thing `Launch.main` asks, before every other mode and anything of AppKit or the app.
    static func runIfAsked() {
        var args = Array(CommandLine.arguments.dropFirst())
        guard let mode = args.first, mode == mcpArgument || mode == meetingsArgument else { return }
        args.removeFirst()
        func leave(_ said: Said) -> Never {
            if said.isError { FileHandle.standardError.write(Data((said.text + "\n").utf8)) } else { print(said.text) }
            exit(said.isError ? 1 : 0)
        }
        func unclear() -> Never {
            FileHandle.standardError.write(Data((usage + "\n").utf8))
            exit(64)
        }
        // `--data <folder>`, right after the mode: a test hook, that folder instead of the app's own.
        var base: URL?
        if args.first == "--data" {
            guard args.count >= 2 else { unclear() }
            base = URL(fileURLWithPath: args[1], isDirectory: true)
            args.removeFirst(2)
        }
        let meetings = Meetings(store: base.map { RecordingsStore(base: $0, readOnly: true) } ?? RecordingsStore(readOnly: true))
        switch (mode, args.first) {
        case (mcpArgument, nil):
            while let line = readLine() {
                guard let reply = meetings.answer(line) else { continue }
                // Nothing but protocol messages goes to stdout; not buffered, the client waits for each.
                FileHandle.standardOutput.write(reply + Data("\n".utf8))
            }
            exit(0)
        case (meetingsArgument, "list") where args.count == 1:
            leave(meetings.list(limit: listLimit.max, before: nil))
        case (meetingsArgument, "text") where args.count == 2:
            leave(meetings.transcript(id: args[1]))
        case (meetingsArgument, "search") where args.count >= 2:
            leave(meetings.search(args.dropFirst().joined(separator: " "), limit: searchLimit.max))
        default:
            unclear()
        }
    }

    // MARK: - The texts

    /// What a client names a meeting by: opaque, the same for the same recording at every look.
    // shortcut: the first 8 characters of the recording's id; two alike would give the newer one, widen it then.
    static func id(_ recording: Recording) -> String {
        String(recording.id.uuidString.lowercased().prefix(8))
    }

    /// "2026-11-27 09:00", local time.
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    // What a tool says about an argument it cannot take (Windows says the same).
    private static let limitWrong = "limit must be a whole number."
    private static let beforeWrong = "before must be a date like 2026-12-02."
    private static let unreadable = "The transcript could not be read."
    private static func notGiven(_ name: String) -> String { "\(name) must be a string that is not empty." }

    /// What is wrong with a tool's arguments: said to the client as the tool's error.
    private struct Wrong: Error { let text: String }

    /// `list_meetings`: a line for each, newest first; `before` is a day, "2026-12-02".
    func list(limit: Int, before: String?) -> Said {
        if let before {
            let shaped = before.utf8.count == 10 && before.utf8.enumerated().allSatisfy { at, byte in
                at == 4 || at == 7 ? byte == UInt8(ascii: "-") : (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            }
            guard shaped else { return (Self.beforeWrong, true) }
        }
        let lines = store.load()
            .map { ($0, Self.stamp.string(from: $0.startedAt)) }
            .filter { before == nil || $0.1.prefix(10) < before! }
            .prefix(limit)
            .map { recording, at in
                "\(Self.id(recording)) | \(at) | \(TimeFormat.durationString(recording.duration)) | \(recording.name) | transcript: \(store.transcriptExists(for: recording) ? "yes" : "no")"
            }
        return (lines.isEmpty ? "No meetings." : lines.joined(separator: "\n"), false)
    }

    /// A transcript's text; nil: there is no transcript file. Throws when there is one and it cannot
    /// be read (not text, macOS refuses the program that started this), or it is a link: one placed
    /// where the transcript goes would hand any file to the client.
    private func text(_ recording: Recording) throws -> String? {
        let file = store.transcriptURL(for: recording)
        do {
            // The file itself, not what a link points at.
            let kind = try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
            guard kind == .typeRegular else { throw Wrong(text: Self.unreadable) }
            return try String(contentsOf: file, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            throw Wrong(text: Self.unreadable)
        }
    }

    /// `get_transcript`: what "Copy text" gives. Only a meeting the list holds now.
    func transcript(id: String) -> Said {
        guard let recording = store.load().first(where: { Self.id($0) == id }) else {
            return ("No meeting with this id. list_meetings gives the ids.", true)
        }
        let found: String?
        do { found = try text(recording) } catch { return (Self.unreadable, true) }
        guard let text = found else { return ("No transcript yet.", true) }
        return ("\(recording.name)\n\(TimeFormat.dateString(recording.startedAt)) · \(TimeFormat.durationString(recording.duration))\n\n\(text)", false)
    }

    /// `search_transcripts`: the lines that hold every word of the query, letter case aside; under
    /// each meeting's own line, newest meeting first; `limit` counts the lines found.
    func search(_ query: String, limit: Int) -> Said {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return (Self.notGiven("query"), true) }
        var blocks: [String] = []
        var left = limit
        for recording in store.load() where left > 0 {
            guard let text = try? text(recording) else { continue }
            let lines = text.split(whereSeparator: \.isNewline)
                .filter { line in
                    let lower = line.lowercased()
                    return words.allSatisfy { lower.contains($0) }
                }
                .prefix(left)
            guard !lines.isEmpty else { continue }
            left -= lines.count
            blocks.append("\(Self.id(recording)) | \(Self.stamp.string(from: recording.startedAt)) | \(recording.name)\n" + lines.joined(separator: "\n"))
        }
        return (blocks.isEmpty ? "No matches." : blocks.joined(separator: "\n\n"), false)
    }

    // MARK: - The MCP server: one JSON-RPC 2.0 message on a line (the stdio transport)

    // Not 2025-03-26: it obliges a server to take batches, and this one takes a message at a time.
    private static let protocols = ["2025-06-18", "2024-11-05"]

    /// What `tools/list` answers. The same as `windows/core/src/meetings-tools.json`
    /// (`Scripts/meetings-test.py` compares the two).
    private static let tools = try! JSONSerialization.jsonObject(with: Data(#"""
        [
          {
            "name": "list_meetings",
            "description": "Lists the recorded meetings, newest first. One line each: id | date and time | length | name | transcript: yes or no.",
            "inputSchema": {
              "type": "object",
              "properties": {
                "limit": { "type": "integer", "minimum": 1, "maximum": 200, "default": 20, "description": "How many meetings to list." },
                "before": { "type": "string", "description": "Only meetings that started before this day, as YYYY-MM-DD." }
              }
            }
          },
          {
            "name": "get_transcript",
            "description": "Gives one meeting's transcript: its name, when it was and how long, then who said what.",
            "inputSchema": {
              "type": "object",
              "properties": {
                "id": { "type": "string", "description": "The meeting's id, as list_meetings gave it." }
              },
              "required": ["id"]
            }
          },
          {
            "name": "search_transcripts",
            "description": "Finds the lines of the transcripts that hold every word of the query, letter case aside. Newest meeting first: the meeting's line (id | date and time | name), under it the lines found.",
            "inputSchema": {
              "type": "object",
              "properties": {
                "query": { "type": "string", "description": "The words to look for." },
                "limit": { "type": "integer", "minimum": 1, "maximum": 100, "default": 20, "description": "How many lines to give." }
              },
              "required": ["query"]
            }
          }
        ]
        """#.utf8))

    /// A tool's `limit`: the default when not given (or null), a whole number brought into 1...max.
    /// Anything else is said, not dropped: the model would believe its limit was kept.
    private static func limit(_ arguments: [String: Any], _ limits: (default: Int, max: Int)) throws -> Int {
        guard let given = arguments["limit"], !(given is NSNull) else { return limits.default }
        // A JSON `true` is a number to Foundation: told apart by its type.
        guard let number = given as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.rounded() == number.doubleValue else { throw Wrong(text: limitWrong) }
        return Int(min(max(number.doubleValue, 1), Double(limits.max)))
    }

    /// A tool's argument that has to be there: a string, not empty.
    private static func given(_ arguments: [String: Any], _ name: String) throws -> String {
        guard let text = arguments[name] as? String, !text.isEmpty else { throw Wrong(text: notGiven(name)) }
        return text
    }

    /// One tool's answer; nil: no such tool. An argument of the wrong kind is the tool's error.
    private func call(_ name: String, _ arguments: [String: Any]) -> Said? {
        do {
            switch name {
            case "list_meetings":
                let limit = try Self.limit(arguments, Self.listLimit)
                guard let before = arguments["before"], !(before is NSNull) else { return list(limit: limit, before: nil) }
                guard let day = before as? String else { throw Wrong(text: Self.beforeWrong) }
                return list(limit: limit, before: day)
            case "get_transcript":
                return transcript(id: try Self.given(arguments, "id"))
            case "search_transcripts":
                let query = try Self.given(arguments, "query")
                return search(query, limit: try Self.limit(arguments, Self.searchLimit))
            default:
                return nil
            }
        } catch {
            return ((error as? Wrong)?.text ?? "\(error)", true)
        }
    }

    /// The answer to one line from the client; nil for a notification, for an answer sent to us (a
    /// message without a method) and for an empty line.
    func answer(_ line: String) -> Data? {
        guard !line.allSatisfy(\.isWhitespace) else { return nil }
        func message(_ id: Any, _ body: [String: Any]) -> Data? {
            try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id].merging(body) { $1 }, options: [.withoutEscapingSlashes])
        }
        func failed(_ id: Any, _ code: Int, _ text: String) -> Data? {
            message(id, ["error": ["code": code, "message": text]])
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(line.utf8), options: [.fragmentsAllowed]) else {
            return failed(NSNull(), -32700, "Parse error")
        }
        // A batch (2025-06-18 has none) or not a message at all.
        guard let request = parsed as? [String: Any] else { return failed(NSNull(), -32600, "Invalid Request") }
        guard let method = request["method"] as? String else { return nil }
        // No id: a notification ("notifications/initialized"), never answered.
        guard let id = request["id"] else { return nil }
        let params = request["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            let theirs = params["protocolVersion"] as? String ?? ""
            result = [
                "protocolVersion": Self.protocols.contains(theirs) ? theirs : Self.protocols[0],
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "typedup", "version": AppInfo.version],
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": Self.tools]
        case "tools/call":
            guard let said = call(params["name"] as? String ?? "", params["arguments"] as? [String: Any] ?? [:]) else {
                return failed(id, -32602, "Unknown tool")
            }
            result = ["content": [["type": "text", "text": said.text]], "isError": said.isError]
        default:
            return failed(id, -32601, "Method not found")
        }
        return message(id, ["result": result])
    }
}
