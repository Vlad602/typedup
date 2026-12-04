import Foundation

/// «Export…»: a transcript as Markdown (for notes and tasks) or as SRT or VTT subtitles (for the
/// screen video or any player). A pure function of the recording's name, its heading line and the
/// `.txt` as it is (`TranscriptCombiner`), the same as Windows' `core/src/export.rs`: both give the
/// same bytes, checked against the same files (`Fixtures/export`, `export-test`).
///
/// Everything is cut at ASCII bytes of the UTF-8 text, so both apps cut alike whatever the language
/// of the call (Swift's own characters would glue "\r\n" and marks after a bracket).
public enum TranscriptExport {
    /// The formats in the order the save panel lists them.
    public enum Format: CaseIterable {
        case markdown, srt, vtt

        public var fileExtension: String {
            switch self {
            case .markdown: return "md"
            case .srt: return "srt"
            case .vtt: return "vtt"
            }
        }

        /// By the extension of the file the save panel gave; anything else is Markdown.
        public init(fileExtension: String) {
            self = Self.allCases.first { $0.fileExtension == fileExtension.lowercased() } ?? .markdown
        }
    }

    /// A speaker's line: `Name [mm:ss]: text`, `[h:mm:ss]` from an hour on.
    private struct Spoken {
        let speaker: String
        /// As written between the brackets.
        let time: String
        let seconds: Int
        let text: String
    }

    /// The file's text. `text`: the transcript as the `.txt` holds it; `heading`: the line «Copy text»
    /// puts under the name ("Nov 30, 2026, 09:00 · 45 min 10 s").
    ///
    /// Markdown keeps every line (a speaker's name in bold). Subtitles keep speakers' lines only: a cue
    /// starts at its line's time and ends at the next line's, but no sooner than a second later; the
    /// last one stays for five seconds.
    public static func render(_ format: Format, name: String, heading: String, text: String) -> String {
        // A byte-order mark (a transcript saved again by an old Notepad) is not part of the first name.
        let bytes = text.utf8.starts(with: [0xEF, 0xBB, 0xBF]) ? text.utf8.dropFirst(3) : text.utf8[...]
        let lines: [[UInt8]] = bytes.split(separator: 0x0A)
            .map { $0.last == 0x0D ? Array($0.dropLast()) : Array($0) }
            .filter { !$0.isEmpty }
        var blocks: [String] = []
        if format == .markdown {
            blocks += ["# \(name)", heading]
            blocks += lines.map { line in
                spoken(line).map { "**\($0.speaker)** [\($0.time)]: \($0.text)" } ?? string(line[...])
            }
        } else {
            let cues = lines.compactMap(spoken)
            if format == .vtt { blocks.append("WEBVTT") }
            for (i, cue) in cues.enumerated() {
                let end = i + 1 < cues.count ? max(cues[i + 1].seconds, cue.seconds + 1) : cue.seconds + 5
                blocks.append(format == .srt
                    ? "\(i + 1)\n\(clock(cue.seconds, ",")) --> \(clock(end, ","))\n\(cue.speaker): \(cue.text)"
                    : "\(clock(cue.seconds, ".")) --> \(clock(end, "."))\n<v \(escape(cue.speaker))>\(escape(cue.text))")
            }
        }
        return blocks.isEmpty ? "" : blocks.joined(separator: "\n\n") + "\n"
    }

    /// The line as a speaker's line, at the first ` [time]: ` in it; nil for any other line.
    private static func spoken(_ line: [UInt8]) -> Spoken? {
        var at = 1   // a name is at least one byte
        while at + 1 < line.count {
            defer { at += 1 }
            guard line[at] == 0x20, line[at + 1] == 0x5B else { continue }                     // " ["
            guard let close = line[(at + 2)...].firstIndex(of: 0x5D) else { return nil }       // "]"
            let text = line[(close + 1)...].dropFirst(2)
            guard line[(close + 1)...].starts(with: [0x3A, 0x20]), !text.isEmpty,              // ": "
                  let seconds = seconds(line[(at + 2)..<close]) else { continue }
            return Spoken(speaker: string(line[..<at]), time: string(line[(at + 2)..<close]), seconds: seconds, text: string(text))
        }
        return nil
    }

    /// `mm:ss` or `h:mm:ss` in seconds; nil for anything else.
    private static func seconds(_ time: ArraySlice<UInt8>) -> Int? {
        func number(_ digits: ArraySlice<UInt8>, _ lengths: ClosedRange<Int>) -> Int? {
            guard lengths.contains(digits.count), digits.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
            return digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        }
        let parts = time.split(separator: 0x3A, omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              let hours = parts.count == 3 ? number(parts[0], 1...4) : 0,
              let minutes = number(parts[parts.count - 2], 2...2), minutes < 60,
              let seconds = number(parts[parts.count - 1], 2...2), seconds < 60 else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }

    /// `00:00:02,000` for SRT, `00:00:02.000` for VTT.
    private static func clock(_ seconds: Int, _ point: String) -> String {
        String(format: "%02d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60) + point + "000"
    }

    /// As WebVTT asks of a cue's text and of a voice's name.
    private static func escape(_ text: String) -> String {
        [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;")].reduce(text) {
            $0.replacingOccurrences(of: $1.0, with: $1.1, options: .literal)
        }
    }

    private static func string(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes, as: UTF8.self)
    }
}
