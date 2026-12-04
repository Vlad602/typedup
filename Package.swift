// swift-tools-version: 6.0
import PackageDescription

// WebRTC's audio processing, built once by Scripts/build-webrtc.sh (build-app.sh runs it).
let webrtc = Context.packageDirectory + "/Vendor/webrtc"
// llama.cpp (local language model for speaker names), built once by Scripts/build-llama.sh.
let llama = Context.packageDirectory + "/Vendor/llama"

// The product's name is Typed Up (the bundle, its binary and its system name are set in
// Scripts/build-app.sh and Scripts/Info.plist). The package and its targets keep the code name
// "Recorder": nobody outside sees it.
let package = Package(
    name: "Recorder",
    platforms: [.macOS(.v15)],
    dependencies: [
        // ASR (on-device Whisper, CoreML/ANE). WhisperKit graduated into the
        // MIT-licensed argmax-oss-swift package as of v1.0.0.
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", from: "1.0.0"),
        // Speaker diarization (pyannote + WeSpeaker, CoreML/ANE). Apache-2.0.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.15.4"),
    ],
    targets: [
        .executableTarget(
            name: "Recorder",
            dependencies: [
                "RecordingDiarization",
                "RecorderAudio",
                "RecorderTranscription",
                "RecorderLogic",
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/Recorder"
        ),
        // Transcription: Whisper ASR + who spoke (sides from the tracks, voices by diarization)
        // + names instead of "Speaker N" (SpeakerNames, local model through CLlama).
        .target(
            name: "RecorderTranscription",
            dependencies: [
                "RecordingDiarization",
                "RecorderAudio",
                "RecorderLogic",
                "CLlama",
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        // Dev-only: transcribes given recordings with the app's own Transcriber (+ --mono for the
        // old by-voice-on-the-mix split), to compare transcripts without touching the app's files.
        .executableTarget(
            name: "transcript-test",
            dependencies: ["RecorderTranscription"]
        ),
        // C face of llama.cpp (load a GGUF model, complete a prompt under a grammar), linked statically.
        .target(
            name: "CLlama",
            cSettings: [.unsafeFlags(["-I", llama + "/include"])],
            linkerSettings: [
                .unsafeFlags(["-L", llama + "/lib"]),
                .linkedLibrary("llama_all"),
                .linkedLibrary("c++"),
                .linkedFramework("Metal"),
                .linkedFramework("Foundation"),
                .linkedFramework("Accelerate"),
            ]
        ),
        // Dev-only: speaker names on given transcripts with the real model, and --check: the
        // rules on a fake model (no model file needed).
        .executableTarget(
            name: "names-test",
            dependencies: ["RecorderTranscription"]
        ),
        // Dev-only: the app's first run of the speech models (ModelSetup: download with progress,
        // first load) into a folder of your choice, to time a first run without touching the app's copy.
        .executableTarget(
            name: "model-setup-test",
            dependencies: ["RecorderTranscription"]
        ),
        // The mix of a call: echo cancellation + noise suppression of the mic (CallMixer).
        .target(
            name: "RecorderAudio",
            dependencies: ["CWebRTCAPM"]
        ),
        // C face of WebRTC's audio processing (AEC3 + noise suppression), linked statically.
        .target(
            name: "CWebRTCAPM",
            cxxSettings: [
                .unsafeFlags(["-I", webrtc + "/include"]),
                .define("WEBRTC_POSIX"),
                .define("WEBRTC_MAC"),
            ],
            linkerSettings: [
                .unsafeFlags(["-L", webrtc + "/lib"]),
                .linkedLibrary("webrtc_apm"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Foundation"),
            ]
        ),
        // Dev-only: runs CallMixer over the raw tracks of an existing recording, to check the
        // echo cancellation on real calls without making one.
        .executableTarget(
            name: "echo-remix",
            dependencies: ["RecorderAudio"]
        ),
        // Checks of FileImport ("Transcribe a file…") on files of its own making; runs with Command Line Tools.
        .executableTarget(
            name: "import-test",
            dependencies: ["RecorderAudio"]
        ),
        .target(
            name: "RecordingDiarization",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]
        ),
        // Pure logic of the app, testable without audio or windows: call detection debounce
        // (CallDebouncer), the app's names on disk and the one-time move from the old ones
        // (AppPaths, RenameMigration), the signed list of releases (ReleaseFeed).
        .target(name: "RecorderLogic"),
        // Dev-only: the signing side of the app's updates — makes the keys, signs and checks the
        // list of releases. Used by Scripts/release.sh and Scripts/release-key.sh.
        .executableTarget(
            name: "release-tool",
            dependencies: ["RecorderLogic"]
        ),
        // Regression checks for the trial and the license (License, StoreCheck); runs with Command Line Tools.
        .executableTarget(
            name: "license-test",
            dependencies: ["RecorderLogic"]
        ),
        // Regression checks for the updates' logic (ReleaseFeed); runs with Command Line Tools.
        .executableTarget(
            name: "update-test",
            dependencies: ["RecorderLogic"]
        ),
        // Regression checks for RenameMigration on folders of its own making; --move OLD NEW and
        // --settings try it on real copies. Runs with Command Line Tools.
        .executableTarget(
            name: "rename-test",
            dependencies: ["RecorderLogic"]
        ),
        // Regression checks for CallDebouncer on a fake clock; runs with Command Line Tools.
        .executableTarget(
            name: "call-debounce-test",
            dependencies: ["RecorderLogic"]
        ),
        // Checks for OldRecordings ("Delete old recordings"); runs with Command Line Tools.
        .executableTarget(
            name: "cleanup-test",
            dependencies: ["RecorderLogic"]
        ),
        // Checks for TranscriptExport ("Export…") against Fixtures/export, the files Windows' checks
        // read too; runs with Command Line Tools.
        .executableTarget(
            name: "export-test",
            dependencies: ["RecorderLogic"]
        ),
        // Checks for RepeatedWords (a word Whisper repeats over noise) against Fixtures/repeated-words,
        // the files Windows' checks read too; runs with Command Line Tools.
        .executableTarget(
            name: "repeats-test",
            dependencies: ["RecorderLogic"]
        ),
        // Model-free regression checks; runs with Command Line Tools, no XCTest.
        .executableTarget(
            name: "diarization-state-test",
            dependencies: [
                "RecordingDiarization",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .executableTarget(
            name: "diag",
            path: "Sources/diag"
        ),
        // A/B harness for the transcription-language change (decision #39):
        // runs old(forced-ru) vs new(detect-once) ASR on given files. Dev-only.
        .executableTarget(
            name: "transcribe-lang-test",
            dependencies: [
                "RecorderLogic",
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/transcribe-lang-test"
        )
    ],
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx17
)
