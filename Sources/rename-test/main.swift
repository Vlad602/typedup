// Dev-only: checks of RenameMigration — the one-time move of what the app kept under its old name
// ("Recorder") to the new one (Typed Up).
//
//   swift build -c release --product rename-test
//   .build/release/rename-test                    # the rules, on folders of its own making
//   .build/release/rename-test --move OLD NEW     # the data-folder move on real copies; prints the outcome
//   .build/release/rename-test --settings         # which settings of the old app would come over (names only)
//
// It never touches the app's real folders unless they are given to --move.
import Foundation
import RecorderLogic

let args = Array(CommandLine.arguments.dropFirst())
let fm = FileManager.default

if let i = args.firstIndex(of: "--move"), i + 2 < args.count {
    let old = URL(fileURLWithPath: args[i + 1], isDirectory: true)
    let new = URL(fileURLWithPath: args[i + 2], isDirectory: true)
    print(RenameMigration.moveFolder(from: old, to: new, marker: AppPaths.manifestName))
    exit(0)
}

if args.contains("--settings") {
    let old = UserDefaults.standard.persistentDomain(forName: AppPaths.formerBundleID) ?? [:]
    let new = UserDefaults.standard.persistentDomain(forName: AppPaths.bundleID) ?? [:]
    let copied = RenameMigration.settingsToCopy(from: old, into: new,
                                                skipping: ["screenRecordingAsked", "speechModelPrepared"])
    print("old domain: \(old.count) keys, new domain: \(new.count) keys, would copy \(copied.count):")
    for key in copied.keys.sorted() { print("  \(key)") }
    print("left behind: \(old.keys.filter { copied[$0] == nil }.sorted().joined(separator: ", "))")
    exit(0)
}

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { failures += 1 }
}

let root = fm.temporaryDirectory.appendingPathComponent("rename-test-\(UUID().uuidString)", isDirectory: true)
defer { try? fm.removeItem(at: root) }

/// A fresh pair of folder paths; `make` creates the named ones, with the manifest where asked.
func pair(_ name: String, old: Bool, oldManifest: Bool = true, new: Bool, newManifest: Bool = false) -> (old: URL, new: URL) {
    let base = root.appendingPathComponent(name, isDirectory: true)
    let oldURL = base.appendingPathComponent("Recorder", isDirectory: true)
    let newURL = base.appendingPathComponent("Typed Up", isDirectory: true)
    if old {
        try! fm.createDirectory(at: oldURL.appendingPathComponent("Recordings"), withIntermediateDirectories: true)
        try! Data("audio".utf8).write(to: oldURL.appendingPathComponent("Recordings/Meeting 1.m4a"))
        if oldManifest { try! Data("[]".utf8).write(to: oldURL.appendingPathComponent(AppPaths.manifestName)) }
    }
    if new {
        try! fm.createDirectory(at: newURL.appendingPathComponent("models"), withIntermediateDirectories: true)
        try! Data("model".utf8).write(to: newURL.appendingPathComponent("models/stray.bin"))
        if newManifest { try! Data("[]".utf8).write(to: newURL.appendingPathComponent(AppPaths.manifestName)) }
    }
    return (oldURL, newURL)
}
func exists(_ url: URL, _ path: String = "") -> Bool {
    fm.fileExists(atPath: path.isEmpty ? url.path : url.appendingPathComponent(path).path)
}

// 1. The usual case: the old folder moves, whole.
do {
    let p = pair("usual", old: true, new: false)
    let step = RenameMigration.moveFolder(from: p.old, to: p.new, marker: AppPaths.manifestName)
    check(step == .moved, "old folder only → moved")
    check(!exists(p.old) && exists(p.new, AppPaths.manifestName) && exists(p.new, "Recordings/Meeting 1.m4a"),
          "… the recordings and their list are in the new folder, the old one is gone")
    check(RenameMigration.moveFolder(from: p.old, to: p.new, marker: AppPaths.manifestName) == .nothingToMove,
          "… and a second run finds nothing to move")
}
// 2. A new install.
do {
    let p = pair("new-install", old: false, new: false)
    let step = RenameMigration.moveFolder(from: p.old, to: p.new, marker: AppPaths.manifestName)
    check(step == .nothingToMove && !exists(p.new), "no old folder → nothing to move, nothing created")
    check(step.isFinal, "… and that is final")
}
// 3. A stray new folder (a tool downloaded models into it): put aside, the old one moves in.
do {
    let p = pair("stray", old: true, new: true)
    let step = RenameMigration.moveFolder(from: p.old, to: p.new, marker: AppPaths.manifestName,
                                          now: Date(timeIntervalSince1970: 1_800_000_000))
    var aside: String?
    if case .movedAfterSettingAside(let name) = step { aside = name }
    check(aside != nil, "new folder without a list of recordings → set aside, old one moved in")
    check(exists(p.new, AppPaths.manifestName) && !exists(p.new, "models/stray.bin"), "… the new folder is the old data")
    check(aside.map { exists(p.new.deletingLastPathComponent().appendingPathComponent($0), "models/stray.bin") } ?? false,
          "… and the stray folder is kept beside it, whole")
}
// 4. Both hold recordings: hands off.
do {
    let p = pair("both", old: true, new: true, newManifest: true)
    let step = RenameMigration.moveFolder(from: p.old, to: p.new, marker: AppPaths.manifestName)
    check(step == .bothInUse && !step.isFinal, "both folders list recordings → left alone, not final")
    check(exists(p.old, "Recordings/Meeting 1.m4a") && exists(p.new, "models/stray.bin"), "… nothing moved in either")
}
// 5. An old folder that was never used for recordings does not push a new one aside.
do {
    let p = pair("old-empty", old: true, oldManifest: false, new: true)
    check(RenameMigration.moveFolder(from: p.old, to: p.new, marker: AppPaths.manifestName) == .bothInUse,
          "old folder without a list + a new folder → left alone")
}
// 6. The log folder: no marker, files get their new names.
do {
    let base = root.appendingPathComponent("logs", isDirectory: true)
    let old = base.appendingPathComponent("Recorder", isDirectory: true)
    let new = base.appendingPathComponent("Typed Up", isDirectory: true)
    try! fm.createDirectory(at: old, withIntermediateDirectories: true)
    try! Data("a".utf8).write(to: old.appendingPathComponent("recorder.log"))
    try! Data("b".utf8).write(to: old.appendingPathComponent("recorder.1.log"))
    check(RenameMigration.moveFolder(from: old, to: new, marker: nil) == .moved, "log folder → moved")
    check(RenameMigration.renameFiles(in: new, AppPaths.formerLogFiles) == 2, "… both log files renamed")
    check(exists(new, AppPaths.logFile) && exists(new, AppPaths.rolledLogFile) && !exists(new, "recorder.log"),
          "… under their new names")
    try! fm.createDirectory(at: old, withIntermediateDirectories: true)
    check(RenameMigration.moveFolder(from: old, to: new, marker: nil) == .bothInUse, "both log folders → left alone")
}
// 7. Settings: everything comes over except what must start over and what is already set.
do {
    let old: [String: Any] = ["autoCapture": false, "ownerName": "A", "screenRecordingAsked": true,
                              "speechModelPrepared": "x@/old", "sourceFolderRules": ["slack": "/tmp/s"]]
    let new: [String: Any] = ["ownerName": "B"]
    let copied = RenameMigration.settingsToCopy(from: old, into: new,
                                                skipping: ["screenRecordingAsked", "speechModelPrepared"])
    check(Set(copied.keys) == ["autoCapture", "sourceFolderRules"], "settings: copied without the two that start over and the one already set")
    check(copied["autoCapture"] as? Bool == false, "… with their values")
}

print(failures == 0 ? "all checks passed" : "\(failures) check(s) FAILED")
exit(failures == 0 ? 0 : 1)
