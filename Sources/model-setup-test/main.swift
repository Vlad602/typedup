// Dev-only: the app's first run of the speech models (`ModelSetup`) — download with its progress,
// then the first load — into a folder of your choice, so a first run can be timed without touching
// the app's own copy in ~/Library/Application Support/Typed Up/models. Prints each phase with the
// time it came.
//
//   swift build -c release --product model-setup-test
//   .build/release/model-setup-test --base /path/to/empty/folder     # first run: downloads 626 MB
//   .build/release/model-setup-test --base /same/folder              # again: only the check + first load
//   .build/release/model-setup-test                                  # the app's own folder (check only)
//   .build/release/model-setup-test --names --base /path/to/folder   # the name model instead (2.5 GB):
//                                                                    # download, sha256 check, the mark
//   .build/release/model-setup-test --names                          # the app's own copy (check only)
//   .build/release/model-setup-test --move-from OLD --base NEW       # the move out of ~/Documents on
//                                                                    # copies: OLD is a hub folder like
//                                                                    # ~/Documents/huggingface; then the
//                                                                    # setup in NEW (nothing to download)
//
// The first load runs every time here (`forcePrepare`); the app does it once per model.
// The speaker models always use FluidAudio's own folder (~34 MB, shared with the app).

import Foundation
import RecorderTranscription

var base: URL? = nil
var names = false
var moveFrom: URL? = nil
var args = CommandLine.arguments.dropFirst()
while let arg = args.popFirst() {
    switch arg {
    case "--base":
        guard let path = args.popFirst() else { print("--base needs a folder"); exit(2) }
        base = URL(fileURLWithPath: path, isDirectory: true)
    case "--names":
        names = true
    case "--move-from":
        guard let path = args.popFirst() else { print("--move-from needs a folder"); exit(2) }
        moveFrom = URL(fileURLWithPath: path, isDirectory: true)
    default:
        print("usage: model-setup-test [--names] [--base FOLDER] [--move-from OLD-HUB-FOLDER]")
        exit(2)
    }
}

if let moveFrom {
    guard let base else { print("--move-from needs --base: never the app's own folder"); exit(2) }
    print("moved: \(ModelStore.moveWhisper(from: moveFrom, into: base))")
}

let started = Date()
func stamp() -> String { String(format: "%7.1fs", Date().timeIntervalSince(started)) }
// Line by line even into a file: a run cut short still shows how far it got.
setvbuf(stdout, nil, _IOLBF, 0)

if names {
    let setup = NameModelSetup(base: base)
    await setup.observe { phase in
        switch phase {
        case .downloading(let share):
            print("\(stamp())  downloading \(share.map { "\(Int($0 * 100))%" } ?? "(size unknown)")")
        default:
            print("\(stamp())  \(phase)")
        }
    }
    let result = await setup.run()
    print("\(stamp())  finished: \(result)")
    exit(result == .ready ? 0 : 1)
}
let setup = ModelSetup(downloadBase: base, forcePrepare: true)
await setup.observe { phase in
    let t = String(format: "%7.1fs", Date().timeIntervalSince(started))
    switch phase {
    case .downloading(let share):
        print("\(t)  downloading \(share.map { "\(Int($0 * 100))%" } ?? "(size unknown)")")
    default:
        print("\(t)  \(phase)")
    }
}
let result = await setup.run()
print(String(format: "%7.1fs  finished: %@", Date().timeIntervalSince(started), "\(result)"))
exit(result.isReady ? 0 : 1)
