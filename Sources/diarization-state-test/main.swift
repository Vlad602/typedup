import Darwin
import FluidAudio
import RecordingDiarization

// Exercises the production boundary with FluidAudio's actual speaker database.
// No test framework, models, downloads, microphone, or private audio needed.
// Use explicit checks, not assert(): this executable also runs in release builds.
var failures = 0
var checks = 0

func check(_ condition: Bool, _ message: String) {
    checks += 1
    if !condition {
        failures += 1
        if failures <= 8 { print("FAIL: \(message)") }
    }
}

func test(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print("\(failures == before ? "PASS" : "FAIL"): \(name)")
}

func speakerCount(_ diarizer: DiarizerManager) -> Int {
    diarizer.speakerManager.getAllSpeakers().count
}

func speaker(_ id: String, coordinate: Int = 0) -> Speaker {
    var embedding = [Float](repeating: 0, count: SpeakerManager.embeddingSize)
    embedding[coordinate] = 1
    return Speaker(id: id, currentEmbedding: embedding)
}

test("fresh state on entry; cleanup on success; return value preserved") {
    let diarizer = DiarizerManager()
    diarizer.speakerManager.initializeKnownSpeakers([speaker("old")])
    let result = RecordingSpeakerSession.run(using: diarizer) {
        check(speakerCount(diarizer) == 0, "previous recording must be cleared")
        diarizer.speakerManager.initializeKnownSpeakers([speaker("current")])
        check(diarizer.speakerManager.hasSpeaker("current"), "current speaker must exist inside session")
        return 42
    }
    check(result == 42, "operation result must be returned")
    check(speakerCount(diarizer) == 0, "successful recording must release speakers")
}

test("cleanup on error; original error propagated") {
    enum ProbeError: Error { case failed }
    let diarizer = DiarizerManager()
    diarizer.speakerManager.initializeKnownSpeakers([speaker("old")])
    do {
        try RecordingSpeakerSession.run(using: diarizer) {
            check(speakerCount(diarizer) == 0, "stale state must be cleared before failing operation")
            diarizer.speakerManager.initializeKnownSpeakers([speaker("partial")])
            throw ProbeError.failed
        }
        check(false, "operation error must not be swallowed")
    } catch ProbeError.failed {
        check(true, "original error propagated")
    } catch {
        check(false, "unexpected error type")
    }
    check(speakerCount(diarizer) == 0, "failed recording must release partial speakers")
}

test("100 independent recordings do not accumulate profiles") {
    let diarizer = DiarizerManager()
    for recording in 0..<100 {
        RecordingSpeakerSession.run(using: diarizer) {
            check(speakerCount(diarizer) == 0, "recording \(recording) must start empty")
            let speakers = (0..<4).map { speaker("\(recording)-\($0)", coordinate: $0) }
            diarizer.speakerManager.initializeKnownSpeakers(speakers)
            check(speakerCount(diarizer) == 4, "only current recording's four speakers may remain")
        }
        check(speakerCount(diarizer) == 0, "recording \(recording) must leave no profiles")
    }
    print("Retained profiles after 100 recordings: \(speakerCount(diarizer))")
}

test("identity preserved within recording; IDs restart in next; returned values survive cleanup") {
    let diarizer = DiarizerManager()
    let embedding = speaker("template").currentEmbedding
    let result = RecordingSpeakerSession.run(using: diarizer) {
        let first = diarizer.speakerManager.assignSpeaker(embedding, speechDuration: 3)
        let second = diarizer.speakerManager.assignSpeaker(embedding, speechDuration: 3)
        check(first != nil, "speaker must be assigned")
        check(first?.id == second?.id, "chunks from one speaker must share identity")
        check(speakerCount(diarizer) == 1, "only one speaker inside recording")
        return first
    }
    check(result?.currentEmbedding == embedding, "returned value must survive cleanup")
    check(speakerCount(diarizer) == 0, "speaker must be released after recording")
    let next = RecordingSpeakerSession.run(using: diarizer) {
        diarizer.speakerManager.assignSpeaker(speaker("other", coordinate: 1).currentEmbedding,
                                            speechDuration: 3)
    }
    check(next != nil && next?.id == result?.id, "new recording must restart speaker IDs")
    check(speakerCount(diarizer) == 0, "next recording must also clean up")
}

print("\(checks) checks, \(failures) failures")
exit(failures == 0 ? 0 : 1)
