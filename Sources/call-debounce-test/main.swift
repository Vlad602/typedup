import Darwin
import Foundation
import RecorderLogic

// Regression checks for CallDebouncer: scripted call activity on a fake clock, polled every
// 1.5 s like MeetingMonitor — and, at the end, for StoppedCall: a recording stopped by hand through
// a restart of the app; and for MicLevel: what the microphone test's meter shows. No audio, no timers, no test framework (runs with Command Line Tools):
//   swift run -c release call-debounce-test
var failures = 0
var checks = 0

func check(_ condition: Bool, _ message: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(message)")
    }
}

let slack = CallDebouncer.Source(id: "slack", isBrowser: false)
let zoom = CallDebouncer.Source(id: "zoom", isBrowser: false)
let chrome = CallDebouncer.Source(id: "chrome", isBrowser: true)
let poll = 1.5

/// Runs `active(t)` for `seconds` and returns (time, event) pairs.
func run(_ seconds: Double, _ active: (Double) -> [CallDebouncer.Source]) -> [(Double, CallDebouncer.Event)] {
    var d = CallDebouncer()
    var out: [(Double, CallDebouncer.Event)] = []
    var t = 0.0
    while t <= seconds {
        for e in d.poll(now: t, active: active(t)) { out.append((t, e)) }
        t += poll
    }
    return out
}

func events(_ r: [(Double, CallDebouncer.Event)]) -> [CallDebouncer.Event] { r.map(\.1) }

func test(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print("\(failures == before ? "PASS" : "FAIL"): \(name)")
}

test("a call starts after the app's 2-poll streak and ends 30 s after it went quiet") {
    let r = run(120) { $0 < 60 ? [slack] : [] }
    check(events(r) == [.started(sourceID: "slack"), .quiet, .ended], "events \(events(r))")
    check(r.first?.0 == 1.5, "started at \(r.first?.0 ?? -1)")
    if r.count == 3 { check(r[2].0 - r[1].0 >= 30 && r[2].0 - r[1].0 < 31.5, "grace \(r[2].0 - r[1].0)") }
}

test("a blip shorter than the grace keeps one call (the old 1.5 s grace split here)") {
    // 19 s gap — the longest seen between two files of one call.
    let r = run(150) { ($0 < 40 || ($0 >= 59 && $0 < 100)) ? [slack] : [] }
    check(events(r) == [.started(sourceID: "slack"), .quiet, .resumed, .quiet, .ended], "events \(events(r))")
}

test("a gap longer than the grace is two calls") {
    let r = run(200) { ($0 < 30 || ($0 >= 75 && $0 < 120)) ? [slack] : [] }
    check(events(r) == [.started(sourceID: "slack"), .quiet, .ended, .started(sourceID: "slack"), .quiet, .ended],
          "events \(events(r))")
}

test("another app taking over while quiet ends this call and starts that one at once") {
    let r = run(120) { $0 < 30 ? [slack] : ($0 >= 33 && $0 < 70 ? [zoom] : []) }
    check(events(r) == [.started(sourceID: "slack"), .quiet, .ended, .started(sourceID: "zoom"), .quiet, .ended],
          "events \(events(r))")
    if let i = r.firstIndex(where: { $0.1 == .started(sourceID: "zoom") }) {
        check(r[i].0 < 37, "zoom started at \(r[i].0), should not wait for slack's grace")
    }
}

test("a browser needs 4 polls, and a short flicker never starts a call") {
    let r = run(60) { $0 >= 10 && $0 < 13 ? [chrome] : [] }
    check(events(r).isEmpty, "flicker gave \(events(r))")
    let r2 = run(60) { $0 < 30 ? [chrome] : [] }
    check(r2.first?.0 == 4.5, "browser started at \(r2.first?.0 ?? -1)")
}

test("a second source active alongside the call's own changes nothing") {
    let r = run(100) { $0 < 50 ? ($0 > 20 ? [slack, chrome] : [slack]) : [] }
    check(events(r) == [.started(sourceID: "slack"), .quiet, .ended], "events \(events(r))")
}

test("the call's source coming back while another flickers resumes, not restarts") {
    let r = run(120) { t in
        if t < 30 { return [slack] }
        if t < 33 { return [chrome] }       // a browser flicker during the quiet stretch
        if t < 40 { return [] }
        return t < 70 ? [slack] : []
    }
    check(events(r) == [.started(sourceID: "slack"), .quiet, .resumed, .quiet, .ended], "events \(events(r))")
}

// MARK: - A recording stopped by hand, through a restart of the app (`StoppedCall`)

let stoppedAt = Date(timeIntervalSince1970: 1_800_000_000)
let stopped = StoppedCall(source: "slack", seen: stoppedAt)

test("the same program in a call right after a quick restart is the stopped call") {
    let launched = stoppedAt.addingTimeInterval(35)
    check(stopped.isStill(source: "slack", launched: launched, now: launched.addingTimeInterval(2)), "35 s off, found at 2 s")
    let late = stoppedAt.addingTimeInterval(StoppedCall.reach)
    check(stopped.isStill(source: "slack", launched: late, now: late.addingTimeInterval(StoppedCall.atLaunch)), "at the edge of both limits")
}

test("another program's call is not the stopped one") {
    let launched = stoppedAt.addingTimeInterval(35)
    check(!stopped.isStill(source: "zoom", launched: launched, now: launched.addingTimeInterval(2)), "zoom")
}

test("a call that begins after the app is up is a new call") {
    let launched = stoppedAt.addingTimeInterval(35)
    check(!stopped.isStill(source: "slack", launched: launched, now: launched.addingTimeInterval(StoppedCall.atLaunch + 1)), "found 21 s in")
    check(!stopped.isStill(source: "slack", launched: launched, now: launched.addingTimeInterval(600)), "found 10 min in")
}

test("a stop from long ago is forgotten: the call at launch is a new one") {
    let launched = stoppedAt.addingTimeInterval(StoppedCall.reach + 1)
    check(!stopped.isStill(source: "slack", launched: launched, now: launched.addingTimeInterval(2)), "a second past the reach")
    let nextDay = stoppedAt.addingTimeInterval(86_400)
    check(!stopped.isStill(source: "slack", launched: nextDay, now: nextDay.addingTimeInterval(2)), "next day")
}

test("the stop is kept in the settings and forgotten on request") {
    let suite = "app.typedup.test.stopped-call.\(ProcessInfo.processInfo.processIdentifier)"
    guard let defaults = UserDefaults(suiteName: suite) else { check(false, "no settings to try with"); return }
    defer { defaults.removePersistentDomain(forName: suite) }
    check(StoppedCall(in: defaults) == nil, "nothing remembered at first")
    stopped.remember(in: defaults)
    check(StoppedCall(in: defaults) == stopped, "read back as written: \(String(describing: StoppedCall(in: defaults)))")
    var later = stopped
    later.seen = stoppedAt.addingTimeInterval(30)
    later.remember(in: defaults)
    check(StoppedCall(in: defaults)?.seen == later.seen, "the time it was last seen moves on")
    StoppedCall.forget(in: defaults)
    check(StoppedCall(in: defaults) == nil, "forgotten")
}

// MicLevel: the meter of Settings' microphone "Test", on the scale the Windows app uses.
do {
    check(MicLevel.meter(peak: 0) == 0, "silence: an empty meter")
    check(MicLevel.meter(peak: 0.0005) == 0, "below -60 dB: empty")
    check(MicLevel.meter(peak: 1) == 1, "full scale: full")
    check(MicLevel.meter(peak: 4) == 1, "over full scale: still full")
    check(abs(MicLevel.meter(peak: 0.01) - 1.0 / 3) < 0.001, "-40 dB: a third")

    func peak<T>(_ samples: [T], float: Bool) -> Float? {
        samples.withUnsafeBytes { MicLevel.peak($0, float: float, bytesPerSample: MemoryLayout<T>.size) }
    }
    check(peak([Float(0.1), -0.5, 0.25, .nan], float: true) == 0.5, "float samples: the loudest, either sign")
    check(peak([Int16(100), .min, 5], float: false) == 1, "16-bit samples: the most negative is full scale")
    check(peak([Int32(1 << 30), -5], float: false) == 0.5, "32-bit samples")
    check(peak([Float](), float: true) == 0, "no samples: silence")
    check(peak([Double(0.5)], float: true) == nil, "a format not read: said so, not shown as silence")
}

print("\(checks) checks, \(failures) failures")
exit(failures == 0 ? 0 : 1)
