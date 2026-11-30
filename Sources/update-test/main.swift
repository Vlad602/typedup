// Dev-only: checks of the app's updates that need neither a network nor the app running — the
// signed list of releases (ReleaseFeed), the updater's notes (UpdateBook), the exchange of bundles
// (BundleSwap) and, given a release to look at, the checks an update passes (UpdateBundle).
//
//   swift build -c release --product update-test
//   .build/release/update-test
//   .build/release/update-test --release dist-test/site/TypedUp-9.0.1.zip 9.0.1 9001 --like "Typed Up.app"
//       # also: that archive against the signature of the app given (a test release, Scripts/release.sh --test)
import Foundation
import RecorderLogic

let args = Array(CommandLine.arguments.dropFirst())
var failures = 0
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { failures += 1 }
}

func problem(_ work: () throws -> Void) -> ReleaseFeed.Problem? {
    do { try work(); return nil } catch let problem as ReleaseFeed.Problem { return problem } catch { return .unreadable("\(error)") }
}

let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("update-test-\(UUID().uuidString)", isDirectory: true)
try! fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }

let ours = ReleaseFeed.newKey()
let stranger = ReleaseFeed.newKey()
let one = Release(version: "1.0.1", build: 120, date: "2026-11-12", minimumSystem: "15.0",
                  file: "TypedUp-1.0.1.zip", size: 26_000_000, sha256: String(repeating: "ab", count: 32),
                  notes: "Echo is gone on calls through speakers — “quotes”, a/slash, кириллица.")
let two = Release(version: "1.1", build: 140, file: "https://elsewhere.example/TypedUp-1.1.zip", size: 1, sha256: "00")

// 1. A list signed by us opens and reads back as written.
let body = try! ReleaseFeed.body([one, two])
let signed = try! ReleaseFeed.sign(body, privateKey: ours.privateKey)
do {
    let opened = try? ReleaseFeed.open(signed, trusting: [ours.publicKey])
    check(opened == [one, two], "a signed list opens and reads back as written")
    check(String(data: signed, encoding: .utf8)?.hasPrefix("ed25519:") == true
            && String(data: body, encoding: .utf8)?.contains("\"version\" : \"1.0.1\"") == true,
          "… the file is text: a signature line, then JSON a person can read")
    check((try? ReleaseFeed.open(signed, trusting: [stranger.publicKey, ours.publicKey])) == [one, two],
          "… and opens when ours is one of several trusted keys")
}

// 2. Anything else does not.
do {
    check(problem { _ = try ReleaseFeed.open(signed, trusting: [stranger.publicKey]) } == .wrongSignature,
          "signed by a key the app doesn't carry → wrong signature")
    let text = String(data: signed, encoding: .utf8)!
    let changed = Data(text.replacingOccurrences(of: "\"build\" : 120", with: "\"build\" : 121").utf8)
    check(changed != signed && problem { _ = try ReleaseFeed.open(changed, trusting: [ours.publicKey]) } == .wrongSignature,
          "one digit of the list changed after signing → wrong signature")
    check(problem { _ = try ReleaseFeed.open(signed + Data(" ".utf8), trusting: [ours.publicKey]) } == .wrongSignature,
          "a byte added at the end → wrong signature")
    let crlf = Data(String(data: signed, encoding: .utf8)!.replacingOccurrences(of: "\n", with: "\r\n").utf8)
    check(problem { _ = try ReleaseFeed.open(crlf, trusting: [ours.publicKey]) } == .wrongSignature,
          "line ends rewritten on the way → wrong signature")
    check(problem { _ = try ReleaseFeed.open(body, trusting: [ours.publicKey]) } == .notSigned,
          "the bare list, no signature line → not signed")
    check(problem { _ = try ReleaseFeed.open(Data("<html>Sign in to Wi-Fi</html>\n".utf8), trusting: [ours.publicKey]) } == .notSigned,
          "somebody's web page instead of the list → not signed")
    check(problem { _ = try ReleaseFeed.open(Data(), trusting: [ours.publicKey]) } == .notSigned, "an empty file → not signed")
    check(problem { _ = try ReleaseFeed.open(signed, trusting: []) } == .wrongSignature, "no trusted keys at all → wrong signature")
    let junk = try! ReleaseFeed.sign(Data("{\"releases\": 5}\n".utf8), privateKey: ours.privateKey)
    if case .unreadable = problem({ _ = try ReleaseFeed.open(junk, trusting: [ours.publicKey]) }) {
        check(true, "ours, but not a list → unreadable")
    } else {
        check(false, "ours, but not a list → unreadable")
    }
}

// 3. A list from a later version of the release command: fields this app has never heard of.
do {
    let later = Data("""
    {"format": 2, "releases": [{"version": "2.0", "build": 300, "file": "a.zip", "size": 5, "sha256": "ff",
                                "channel": "beta", "delta": {"from": 120, "file": "d.bin"}}]}

    """.utf8)
    let opened = try? ReleaseFeed.open(try! ReleaseFeed.sign(later, privateKey: ours.privateKey), trusting: [ours.publicKey])
    check(opened == [Release(version: "2.0", build: 300, file: "a.zip", size: 5, sha256: "ff")],
          "unknown fields are skipped, absent optional ones are nil")
}

// 4. Which release to move to.
do {
    let mac15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 6, patchVersion: 1)
    func build(_ n: Int, minimum: String? = nil) -> Release {
        Release(version: "v\(n)", build: n, minimumSystem: minimum, file: "f", size: 1, sha256: "00")
    }
    let list = [build(110), build(120), build(130, minimum: "15.0"), build(140, minimum: "16.0")]
    check(ReleaseFeed.newest(in: list, after: 117, system: mac15)?.build == 130,
          "the newest release that runs on this macOS (140 wants macOS 16)")
    check(ReleaseFeed.newest(in: list, after: 130, system: mac15) == nil, "already on it → nothing")
    check(ReleaseFeed.newest(in: list, after: 500, system: mac15) == nil, "the list is older than the app → nothing: never back")
    check(ReleaseFeed.newest(in: list, after: 117, system: mac15, skipping: [130])?.build == 120,
          "a release that failed on this Mac is passed over")
    check(ReleaseFeed.newest(in: [], after: 1, system: mac15) == nil, "an empty list → nothing")
    let mac16 = OperatingSystemVersion(majorVersion: 16, minorVersion: 0, patchVersion: 0)
    check(ReleaseFeed.newest(in: list, after: 117, system: mac16)?.build == 140, "on macOS 16 the same list gives 140")
    func runs(_ minimum: String?, _ major: Int, _ minor: Int, _ patch: Int) -> Bool {
        ReleaseFeed.newest(in: [build(2, minimum: minimum)], after: 1,
                           system: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)) != nil
    }
    check(runs("15", 15, 0, 0) && runs("15.0", 15, 0, 0) && runs("15.0.0", 15, 0, 0) && runs(nil, 12, 0, 0),
          "a minimum of 15, 15.0 or 15.0.0 runs on 15.0.0; no minimum runs anywhere")
    check(!runs("15.1", 15, 0, 9) && runs("15.1", 15, 1, 0) && runs("15.1", 16, 0, 0) && !runs("15.6.2", 15, 6, 1),
          "minor and patch numbers count: 15.1 not on 15.0.9, 15.6.2 not on 15.6.1")
    check(!runs("", 27, 0, 0) && !runs("fifteen", 27, 0, 0) && !runs("15.x", 27, 0, 0) && !runs("1.2.3.4", 27, 0, 0),
          "a minimum that cannot be read → not installed")
}

// 5. Where the archive is.
do {
    let list = URL(string: "https://updates.typedup.app/releases.txt")!
    check(ReleaseFeed.address(of: one, listAt: list)?.absoluteString == "https://updates.typedup.app/TypedUp-1.0.1.zip",
          "a bare file name is beside the list")
    check(ReleaseFeed.address(of: two, listAt: list)?.absoluteString == "https://elsewhere.example/TypedUp-1.1.zip",
          "a full address stays as it is")
    let local = URL(fileURLWithPath: "/tmp/site/releases.txt")
    check(ReleaseFeed.address(of: one, listAt: local)?.path == "/tmp/site/TypedUp-1.0.1.zip", "… and so with a list in a folder")
}

// 6. The public keys the app carries.
do {
    let text = """
    # Typed Up: public keys of releases, one per line.

    \(ours.publicKey.base64EncodedString())   2026-11-11, the first key
      \(stranger.publicKey.base64EncodedString())
    not-a-key
    QUJD   too short
    #\(ReleaseFeed.newKey().publicKey.base64EncodedString())  commented out
    """
    check(ReleaseFeed.keys(in: text) == [ours.publicKey, stranger.publicKey],
          "keys are read one per line; notes, comments and anything that isn't a key are passed over")
    check((try? ReleaseFeed.publicKey(of: ours.privateKey)) == ours.publicKey, "the public half is found from the private one")
}

// 7. sha256 of a file.
do {
    let file = root.appendingPathComponent("abc.bin")
    try! Data("abc".utf8).write(to: file)
    check((try? ReleaseFeed.hexSHA256(of: file)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
          "sha256 of a small file is the known one")
    let big = root.appendingPathComponent("big.bin")
    try! Data(repeating: 0x61, count: 3_000_000).write(to: big)   // read in three pieces
    let whole = Process()
    whole.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
    whole.arguments = ["-a", "256", big.path]
    let pipe = Pipe()
    whole.standardOutput = pipe
    try! whole.run()
    whole.waitUntilExit()
    let expected = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.split(separator: " ").first.map(String.init)
    check(expected != nil && (try? ReleaseFeed.hexSHA256(of: big)) == expected, "… and of a file read in pieces it is what shasum says")
    check((try? ReleaseFeed.hexSHA256(of: root.appendingPathComponent("absent"))) == nil, "a missing file is an error, not a hash")
}

// 8. The updater's notes.
do {
    let folder = root.appendingPathComponent("book", isDirectory: true)
    check(UpdateBook.load(from: folder) == UpdateBook(), "no notes yet → empty ones")
    var book = UpdateBook()
    book.staged = .init(version: "1.0.1", build: 120, notes: "What changed.", bundle: "120/new")
    book.pending = .init(fromVersion: "1.0", fromBuild: 119, toVersion: "1.0.1", toBuild: 120,
                         backup: "/somewhere/120/new", since: Date(timeIntervalSince1970: 1_800_000_000))
    book.rolledBack = .init(version: "1.0.1", build: 120, when: Date(timeIntervalSince1970: 1_800_000_100), why: "did not start")
    book.lastChecked = Date(timeIntervalSince1970: 1_800_000_200)
    book.noteFailure(of: 120)
    try! book.save(to: folder)
    check(UpdateBook.load(from: folder) == book, "notes are read back as written")
    book.noteFailure(of: 120)
    check(book.givenUp.isEmpty, "two failures of a build → still worth another try")
    book.noteFailure(of: 120)
    check(book.givenUp == [120], "three → given up")
    var other = UpdateBook()
    other.noteFailure(of: 130, final: true)
    check(other.givenUp == [130], "a build that was put in place and did not start → given up at once")
    try! Data(#"{"lastChecked": "2026-11-11T10:00:00Z", "somethingNew": 5}"#.utf8)
        .write(to: folder.appendingPathComponent("state.json"))
    let partial = UpdateBook.load(from: folder)
    check(partial.lastChecked != nil && partial.failures.isEmpty && partial.staged == nil,
          "notes from another version of the app (a field missing, a field unknown) are read")
    try! Data("not json".utf8).write(to: folder.appendingPathComponent("state.json"))
    check(UpdateBook.load(from: folder) == UpdateBook(), "notes that cannot be read → empty ones")
}

// 9. Bundles trading places.
do {
    func bundle(_ name: String, _ content: String) -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try! fm.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try! Data(content.utf8).write(to: url.appendingPathComponent("Contents/version"))
        return url
    }
    func holds(_ url: URL) -> String? {
        (try? Data(contentsOf: url.appendingPathComponent("Contents/version"))).flatMap { String(data: $0, encoding: .utf8) }
    }
    let installed = bundle("Applications/Typed Up.app", "old")
    let new = bundle("Updates/120/new", "new")
    let backup = try? BundleSwap.install(new, over: installed)
    check(holds(installed) == "new" && backup == new && holds(new) == "old",
          "the new version takes the app's place; the old one is where the new one waited")
    try? BundleSwap.exchange(new, installed)
    check(holds(installed) == "old" && holds(new) == "new", "… and they trade back the same way (the way back)")

    let beside = try? BundleSwap.install(new, over: installed, copyBeside: true)
    check(holds(installed) == "new" && beside != nil && beside != new && beside.flatMap(holds) == "old"
            && beside?.deletingLastPathComponent() == installed.deletingLastPathComponent()
            && beside?.lastPathComponent.hasPrefix(".") == true && beside?.pathExtension != "app",
          "across volumes: copied beside the app first; the old version is left there, hidden, not as an .app")
    check(!fm.fileExists(atPath: new.path), "… and the copy it was made from is gone")
    let listing = (try? fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path)) ?? []
    check(listing.count == 2, "… nothing else is left in the app's folder")

    let absent = root.appendingPathComponent("Updates/absent", isDirectory: true)
    var refused = false
    do { _ = try BundleSwap.install(absent, over: installed) } catch { refused = true }
    check(refused && holds(installed) == "new", "nothing to install → an error, and the app is untouched")
}

// 10. A real release against a real signature (only when given one).
if let i = args.firstIndex(of: "--release"), i + 3 < args.count, let j = args.firstIndex(of: "--like"), j + 1 < args.count,
   let build = Int(args[i + 3]) {
    let archive = URL(fileURLWithPath: args[i + 1])
    let version = args[i + 2]
    let reference = URL(fileURLWithPath: args[j + 1])
    let identifier = AppPaths.bundleID
    func problem(_ work: () throws -> Void) -> UpdateBundle.Problem? {
        do { try work(); return nil } catch let problem as UpdateBundle.Problem { return problem } catch { return .unpacking("\(error)") }
    }
    func run(_ tool: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try! process.run()
        process.waitUntilExit()
    }
    guard let ours = try? UpdateBundle.requirement(ofBundleAt: reference) else {
        print("FAIL can't read the signature of \(reference.path)")
        exit(1)
    }
    print("    signer of the reference app: \(UpdateBundle.text(of: ours))")
    check(!UpdateBundle.isAdHoc(ours), "the reference app is signed with a certificate, not ad-hoc")

    let unpacked = try? UpdateBundle.unpack(archive, into: root.appendingPathComponent("unpacked", isDirectory: true))
    check(unpacked?.pathExtension == "app", "the archive unpacks to one app")
    if let unpacked {
        // As the updater keeps it: without ".app" in the name.
        let staged = root.appendingPathComponent("staged/new", isDirectory: true)
        try! fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! fm.moveItem(at: unpacked, to: staged)
        check(problem { try UpdateBundle.check(staged, identifier: identifier, version: version, build: build, signedLike: ours) } == nil,
              "it is the app in the version promised, whole, signed by the signer of the reference app")
        if case .wrongApp = problem({ try UpdateBundle.check(staged, identifier: identifier, version: version, build: build + 1, signedLike: ours) }) {
            check(true, "another build number than the list says → not the app promised")
        } else {
            check(false, "another build number than the list says → not the app promised")
        }
        if case .wrongApp = problem({ try UpdateBundle.check(staged, identifier: "com.example.other", version: version, build: build, signedLike: ours) }) {
            check(true, "another app → not the app promised")
        } else {
            check(false, "another app → not the app promised")
        }
        let executable = "TypedUp"
        check(problem { try UpdateBundle.probe(staged, executable: executable, expecting: "Typed Up \(version) (\(build))") } == nil,
              "asked for its version from a folder without .app in its name, it answers")
        if case .doesNotStart = problem({ try UpdateBundle.probe(staged, executable: executable, expecting: "Typed Up 0.0 (0)") }) {
            check(true, "another answer than expected → does not start")
        } else {
            check(false, "another answer than expected → does not start")
        }
        if case .doesNotStart = problem({ try UpdateBundle.probe(staged, executable: "Absent", expecting: "x") }) {
            check(true, "no program to start → does not start")
        } else {
            check(false, "no program to start → does not start")
        }

        // A file changed after signing.
        let tampered = root.appendingPathComponent("tampered", isDirectory: true)
        try! fm.copyItem(at: staged, to: tampered)
        let license = try! fm.contentsOfDirectory(at: tampered.appendingPathComponent("Contents/Resources/Licenses"),
                                                 includingPropertiesForKeys: nil)[0]
        try! Data("changed".utf8).write(to: license)
        if case .wrongSignature = problem({ try UpdateBundle.check(tampered, identifier: identifier, version: version, build: build, signedLike: ours) }) {
            check(true, "one file changed after signing → wrong signature")
        } else {
            check(false, "one file changed after signing → wrong signature")
        }
        // A file added.
        let added = root.appendingPathComponent("added", isDirectory: true)
        try! fm.copyItem(at: staged, to: added)
        try! Data("extra".utf8).write(to: added.appendingPathComponent("Contents/Resources/extra.txt"))
        if case .wrongSignature = problem({ try UpdateBundle.check(added, identifier: identifier, version: version, build: build, signedLike: ours) }) {
            check(true, "a file added after signing → wrong signature")
        } else {
            check(false, "a file added after signing → wrong signature")
        }
        // The same app, validly signed — by someone else (ad-hoc stands in for another certificate).
        let resigned = root.appendingPathComponent("resigned", isDirectory: true)
        try! fm.copyItem(at: staged, to: resigned)
        run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", resigned.path])
        let theirs = try? UpdateBundle.requirement(ofBundleAt: resigned)
        check(theirs.map(UpdateBundle.isAdHoc) == true, "(the copy signed anew is ad-hoc signed, and valid as such)")
        if case .wrongSignature = problem({ try UpdateBundle.check(resigned, identifier: identifier, version: version, build: build, signedLike: ours) }) {
            check(true, "validly signed by someone else → wrong signature")
        } else {
            check(false, "validly signed by someone else → wrong signature")
        }
        if let theirs {
            check(problem { try UpdateBundle.check(resigned, identifier: identifier, version: version, build: build, signedLike: theirs) } == nil,
                  "… while against its own signature it passes: the refusal above is about the signer")
        }
    }
} else if args.contains("--release") {
    print("FAIL usage: --release ARCHIVE VERSION BUILD --like APP")
    failures += 1
}

print(failures == 0 ? "\nall checks passed" : "\n\(failures) check(s) FAILED")
exit(failures == 0 ? 0 : 1)
