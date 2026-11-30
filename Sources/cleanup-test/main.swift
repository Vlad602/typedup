import Darwin
import Foundation
import RecorderLogic

// Checks for OldRecordings (Settings → "Delete old recordings"): the age cutoff and what is kept.
// No test framework (runs with Command Line Tools):
//   swift run cleanup-test
var failures = 0

func check(_ condition: Bool, _ message: String) {
    if !condition {
        failures += 1
        print("FAIL: \(message)")
    }
}

let now = Date(timeIntervalSince1970: 1_800_000_000)
let day = 86_400.0
func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * day) }

let list: [(id: String, startedAt: Date)] = [
    ("today", ago(0.1)),
    ("six", ago(6.9)),
    ("seven-exact", ago(7)),
    ("seven-and-a-bit", ago(7.01)),
    ("ten", ago(10)),
    ("forty", ago(40)),
    ("future", now.addingTimeInterval(3600)),  // a clock set back since: never old
]

check(OldRecordings.due(list, days: 7, now: now) == ["forty", "ten", "seven-and-a-bit"],
      "7 days: older than the cutoff only, oldest first")
check(OldRecordings.due(list, days: 14, now: now) == ["forty"], "14 days")
check(OldRecordings.due(list, days: 30, now: now) == ["forty"], "30 days")
check(OldRecordings.due(list, days: 90, now: now).isEmpty, "90 days: none that old")
check(OldRecordings.due(list, days: 0, now: now).isEmpty, "off selects nothing")
check(OldRecordings.due(list, days: 1, now: now).isEmpty, "an age not offered selects nothing")
check(OldRecordings.due(list, days: -7, now: now).isEmpty, "a negative age selects nothing")
check(OldRecordings.due(list, days: 7, now: now, keep: ["ten", "forty"]) == ["seven-and-a-bit"],
      "kept ones (being transcribed, playing) are left")
check(OldRecordings.due([(id: String, startedAt: Date)](), days: 7, now: now).isEmpty, "empty list")

// What the cleanup trashed before: known by path and size, forgotten after 120 days.
let trashed = [
    OldRecordings.Trashed(path: "/r/a.m4a", size: 100, at: ago(10)),
    OldRecordings.Trashed(path: "/r/b.m4a", size: 200, at: ago(121)),
]
check(OldRecordings.wasTrashed(path: "/r/a.m4a", size: 100, in: trashed), "put back from the Trash: known")
check(!OldRecordings.wasTrashed(path: "/r/a.m4a", size: 101, in: trashed), "same path, other size: another file")
check(!OldRecordings.wasTrashed(path: "/r/c.m4a", size: 100, in: trashed), "other path")
check(OldRecordings.pruned(trashed, now: now) == [trashed[0]], "older than 120 days forgotten")

print(failures == 0 ? "PASS: cleanup-test" : "\(failures) failure(s)")
exit(failures == 0 ? 0 : 1)
