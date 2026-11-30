// Dev-only: the signing side of the app's updates. Scripts/release.sh and Scripts/release-key.sh
// call it; it is not part of the app.
//
//   release-tool keygen                      # a new pair of keys: "private <base64>" and "public <base64>"
//   release-tool public                      # the public half of the key in $TYPEDUP_RELEASE_KEY
//   release-tool list --version 1.0.1 --build 120 --archive TypedUp-1.0.1.zip --keys Resources/release-keys.txt \
//                     --out releases.txt [--file NAME] [--minimum-system 15.0] [--date 2026-11-12] [--notes TEXT]
//                                            # the signed list with this one release (size and sha256 from the archive)
//   release-tool verify releases.txt --keys Resources/release-keys.txt
//                                            # opens a list the way the app does and prints what is in it
//
// The private key comes in through the environment (TYPEDUP_RELEASE_KEY, base64), never as an
// argument: arguments are visible to every process on the Mac.
import Foundation
import RecorderLogic

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
guard !args.isEmpty else {
    fail("usage: release-tool keygen | public | list … | verify FILE --keys FILE   (see the top of Sources/release-tool/main.swift)")
}
let command = args.removeFirst()

/// Takes `--name value` out of the arguments.
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}

func privateKey() -> Data {
    guard let text = ProcessInfo.processInfo.environment["TYPEDUP_RELEASE_KEY"],
          let key = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)), key.count == 32
    else { fail("no release key: TYPEDUP_RELEASE_KEY must hold the private key (Scripts/release-key.sh)") }
    return key
}

func trustedKeys(_ path: String) -> [Data] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("can't read the keys file \(path)") }
    let keys = ReleaseFeed.keys(in: text)
    guard !keys.isEmpty else { fail("no public key in \(path)") }
    return keys
}

func describe(_ release: Release) -> String {
    var line = "\(release.version) (\(release.build))"
    if let date = release.date { line += ", \(date)" }
    if let minimum = release.minimumSystem { line += ", macOS \(minimum)+" }
    line += ": \(release.file), \(release.size) bytes, sha256 \(release.sha256)"
    if let notes = release.notes { line += "\n    \(notes)" }
    return line
}

switch command {
case "keygen":
    let pair = ReleaseFeed.newKey()
    print("private \(pair.privateKey.base64EncodedString())")
    print("public \(pair.publicKey.base64EncodedString())")

case "public":
    do {
        print(try ReleaseFeed.publicKey(of: privateKey()).base64EncodedString())
    } catch {
        fail("the release key can't be used: \(error)")
    }

case "list":
    guard let version = option("--version"), let buildText = option("--build"), let build = Int(buildText),
          let archive = option("--archive"), let keysPath = option("--keys"), let out = option("--out")
    else { fail("list needs --version, --build, --archive, --keys and --out") }
    let archiveURL = URL(fileURLWithPath: archive)
    guard let size = (try? FileManager.default.attributesOfItem(atPath: archive)[.size]) as? Int64, size > 0,
          let sha256 = try? ReleaseFeed.hexSHA256(of: archiveURL)
    else { fail("can't read the archive \(archive)") }
    let today = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
    let release = Release(version: version, build: build, date: option("--date") ?? today,
                          minimumSystem: option("--minimum-system"),
                          file: option("--file") ?? archiveURL.lastPathComponent,
                          size: size, sha256: sha256, notes: option("--notes").flatMap { $0.isEmpty ? nil : $0 })
    guard args.isEmpty else { fail("not understood: \(args.joined(separator: " "))") }
    do {
        let signed = try ReleaseFeed.sign(try ReleaseFeed.body([release]), privateKey: privateKey())
        // What the app will do with it. A list signed by a key the app doesn't carry would be
        // published in vain: no installed copy would take it.
        let opened = try ReleaseFeed.open(signed, trusting: trustedKeys(keysPath))
        guard opened == [release] else { fail("the signed list does not read back as written") }
        try signed.write(to: URL(fileURLWithPath: out), options: .atomic)
        print(describe(release))
    } catch ReleaseFeed.Problem.wrongSignature {
        fail("the release key is not among the keys in \(keysPath): the app would not take this list")
    } catch {
        fail("the list was not made: \(error)")
    }

case "verify":
    guard let keysPath = option("--keys"), let path = args.first, args.count == 1 else { fail("verify needs FILE and --keys FILE") }
    guard let file = FileManager.default.contents(atPath: path) else { fail("can't read \(path)") }
    do {
        let releases = try ReleaseFeed.open(file, trusting: trustedKeys(keysPath))
        for release in releases.sorted(by: { $0.build > $1.build }) { print(describe(release)) }
        if releases.isEmpty { print("(the list is empty)") }
    } catch {
        fail("the app would not take this list: \(error)")
    }

default:
    fail("unknown command \(command)")
}
