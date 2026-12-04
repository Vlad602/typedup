import Darwin
import Foundation
import RecorderLogic

// Regression checks for TranscriptExport («Export…»: a transcript as Markdown, SRT or VTT). The cases
// and what each must give are files in Fixtures/export, read by Windows' checks too
// (windows/core/src/export.rs), so both apps give the same bytes. No test framework (runs with
// Command Line Tools):
//   swift run export-test
var failures = 0
var checks = 0

func check(_ condition: Bool, _ message: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(message)")
    }
}

let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("Fixtures/export")

func read(_ file: String) -> String {
    guard let text = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8) else {
        check(false, "\(file): not read")
        return ""
    }
    return text
}

for name in ["plain", "hour", "same-second", "escapes", "other-line", "empty"] {
    let text = read("\(name).txt")
    for format in TranscriptExport.Format.allCases {
        let file = "\(name).\(format.fileExtension)"
        let got = TranscriptExport.render(format, name: "Weekly sync", heading: "Nov 30, 2026, 09:00 · 45 min 10 s", text: text)
        check(got == read(file), "\(file): got\n\(got)")
    }
}

// Windows' line ends change nothing.
let crlf = "Me [00:02]: Hello.\r\n\r\nSpeaker 2 [00:06]: Hi.\r\n"
check(TranscriptExport.render(.srt, name: "", heading: "", text: crlf)
        == TranscriptExport.render(.srt, name: "", heading: "", text: crlf.replacingOccurrences(of: "\r", with: "")),
      "\\r\\n and \\n give the same subtitles")

// A byte-order mark at the start is not part of the first speaker's name.
for format in TranscriptExport.Format.allCases {
    check(TranscriptExport.render(format, name: "n", heading: "h", text: "\u{FEFF}Me [00:02]: Hello.")
            == TranscriptExport.render(format, name: "n", heading: "h", text: "Me [00:02]: Hello."),
          "a byte-order mark, .\(format.fileExtension)")
}

// Only a time makes a speaker's line: everything else gives no cue.
for line in ["Me [1:2]: no", "Me [00:61]: no", "Me [00:02]:no", "Me [00:02]: ", " [00:02]: no", "Me [00:02] no", "Me [0:00:02:01]: no"] {
    check(TranscriptExport.render(.srt, name: "", heading: "", text: line) == "", "not a speaker's line: \(line)")
}
check(TranscriptExport.render(.srt, name: "", heading: "", text: "Me [x] [12:00:05]: the [00:01]: rest")
        == "1\n12:00:05,000 --> 12:00:10,000\nMe [x]: the [00:01]: rest\n", "the first time in the line is the line's time")

// The format is the file's extension.
check(TranscriptExport.Format(fileExtension: "SRT") == .srt, "SRT")
check(TranscriptExport.Format(fileExtension: "vtt") == .vtt, "vtt")
check(TranscriptExport.Format(fileExtension: "md") == .markdown, "md")
check(TranscriptExport.Format(fileExtension: "") == .markdown, "no extension is Markdown")

// "Copy Setup Command" (MeetingsSetup): the path in quotes, what a shell reads inside them escaped.
check(MeetingsSetup.claudeCommand(executable: "/Applications/Typed Up.app/Contents/MacOS/TypedUp")
    == #"claude mcp add --scope user typedup -- "/Applications/Typed Up.app/Contents/MacOS/TypedUp" --mcp"#, "setup command, a space")
check(MeetingsSetup.claudeCommand(executable: #"/a "b"/$c/`d`/e\f"#)
    == #"claude mcp add --scope user typedup -- "/a \"b\"/\$c/\`d\`/e\\f" --mcp"#, "setup command, what a shell reads")

print(failures == 0 ? "OK: \(checks) checks" : "\(failures) of \(checks) checks failed")
exit(failures == 0 ? 0 : 1)
