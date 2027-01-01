#!/usr/bin/env bash
#
# Builds "Typed Up.app" from the Swift package and code-signs it.
# Requires only the Command Line Tools (no full Xcode).
#
# A release is built by Scripts/release.sh, which calls this script with:
#   APP_OUT          the folder to build the bundle in (default: the repository — the build you run)
#   RELEASE_VERSION  the version people see, "1.0.1"; marks the bundle as a release: its updater is on
#   BUILD_NUMBER     instead of the commit count
#   SIGN_IDENTITY    instead of "Recorder Dev"
#   EXTRA_RELEASE_KEY  one more public key the bundle trusts (the throwaway key of a test release)
#   TEST_RELEASE     1: a release to be tried, not given out — the knobs that stand in for the
#                    store work in it (Licensing)
#   DEV_FAIL_AT_LAUNCH "exit" or "hang": a test release that answers --version and then does not
#                    start — to try the updater's way back (Launch.main)
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# The product is Typed Up: the bundle "Typed Up.app" and the binary inside it, "TypedUp" (one
# word, so `pkill -x TypedUp` and the names of crash reports stay simple). Both are made from the
# SwiftPM product "Recorder" — the code keeps its old name; see Sources/RecorderLogic/AppPaths.swift.
APP_NAME="Typed Up"
EXECUTABLE="TypedUp"
PRODUCT="Recorder"
CONFIG="${1:-release}"

# Echo cancellation library (WebRTC), built once from a pinned source; no-op when up to date.
bash "$ROOT/Scripts/build-webrtc.sh"
# Local language model engine (llama.cpp) for speaker names, the same way.
bash "$ROOT/Scripts/build-llama.sh"

echo "==> swift build -c $CONFIG"
swift build -c "$CONFIG"

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/$PRODUCT"
if [[ ! -f "$BIN" ]]; then
    echo "error: built binary not found at $BIN" >&2
    exit 1
fi

APP_OUT="${APP_OUT:-$ROOT}"
RELEASE_VERSION="${RELEASE_VERSION:-}"
mkdir -p "$APP_OUT"
APP="$APP_OUT/$APP_NAME.app"
echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$EXECUTABLE"
cp "$ROOT/Scripts/Info.plist" "$APP/Contents/Info.plist"

# Stamp what this build is, before codesign seals Info.plist (see Sources/Recorder/AppInfo.swift):
# build number = commit count, GitCommit = the exact source ("+" = uncommitted code).
if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    BUILD_NUMBER="${BUILD_NUMBER:-$(( 200 + $(git -C "$ROOT" rev-list --count HEAD) ))}"  # 200: as Scripts/release.sh BUILD_BASE
    COMMIT="$(git -C "$ROOT" rev-parse --short HEAD)"
    git -C "$ROOT" diff --quiet HEAD -- Sources Package.swift Scripts || COMMIT="$COMMIT+"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :GitCommit string $COMMIT" "$APP/Contents/Info.plist"
fi
# A release: the version it goes out under, and the mark that switches its updater on
# (AppInfo.isRelease). A build made here to be run from the repository has neither — it must not
# replace itself with something from the site.
if [[ -n "$RELEASE_VERSION" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $RELEASE_VERSION" "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :ReleaseBuild bool true" "$APP/Contents/Info.plist"
    if [[ -n "${TEST_RELEASE:-}" ]]; then
        /usr/libexec/PlistBuddy -c "Add :TestRelease bool true" "$APP/Contents/Info.plist"
    fi
    if [[ -n "${DEV_FAIL_AT_LAUNCH:-}" ]]; then
        /usr/libexec/PlistBuddy -c "Add :DevFailAtLaunch string $DEV_FAIL_AT_LAUNCH" "$APP/Contents/Info.plist"
    fi
fi
echo "    version: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist") ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")) · ${COMMIT:-no git}${RELEASE_VERSION:+ · release}"

# SwiftPM resource bundles (e.g. WhisperKit/FluidAudio CoreML assets) live next to
# the built binary as *.bundle. Bundle.module resolves them relative to the
# executable, so they must sit beside it inside Contents/MacOS.
shopt -s nullglob
for bundle in "$BIN_DIR"/*.bundle; do
    echo "    bundling $(basename "$bundle")"
    cp -R "$bundle" "$APP/Contents/MacOS/"
done
shopt -u nullglob

# App icon: generate from the vector source if missing, then bundle it.
ICON="$ROOT/Resources/AppIcon.icns"
if [[ ! -f "$ICON" ]]; then
    echo "==> generating app icon"
    swift "$ROOT/Scripts/make-appicon.swift" "$ROOT/Resources/AppIcon.iconset"
    iconutil -c icns "$ROOT/Resources/AppIcon.iconset" -o "$ICON"
fi
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
# The app's other languages (Sources/RecorderLogic/AppLanguage.swift); the .lproj folders hold the
# permission questions and tell macOS which languages the app has.
cp "$ROOT/Resources/strings.json" "$APP/Contents/Resources/"
cp -R "$ROOT/Resources/"{en,ru,uk}.lproj "$APP/Contents/Resources/"
# The public keys of releases: an update is taken only from a list signed by one of them. The keys
# alone — the file's notes for developers stay here.
grep -v '^#' "$ROOT/Resources/release-keys.txt" > "$APP/Contents/Resources/release-keys.txt" || true
if [[ -n "${EXTRA_RELEASE_KEY:-}" ]]; then
    printf '%s   a test release: not a key of real releases\n' "$EXTRA_RELEASE_KEY" >> "$APP/Contents/Resources/release-keys.txt"
fi
# Acknowledgements (Settings → Acknowledgements…, LicensesView): one text file per component, its
# file name is the name in the list.
# - Libraries linked into the binary. WebRTC audio processing (BSD, with the code it carries
#   inside), abseil (Apache-2.0), llama.cpp (MIT): written by their build scripts. WhisperKit (MIT,
#   with its notice for the swift-transformers code inside) and FluidAudio (Apache-2.0, with the
#   licenses of the two libraries inside): from the package checkouts — the pinned versions' texts.
# - Models the app downloads (Resources/Licenses): Whisper, the speaker models, Qwen3.
LICENSES="$APP/Contents/Resources/Licenses"
CHECKOUTS="$ROOT/.build/checkouts"
RULE="--------------------------------------------------------------------------------"
mkdir -p "$LICENSES"
cp "$ROOT/Vendor/webrtc/LICENSES/"*.txt "$LICENSES/"
cp "$ROOT/Vendor/llama/LICENSES/"*.txt "$LICENSES/"
cp "$ROOT/Resources/Licenses/"*.txt "$LICENSES/"
{
    cat "$CHECKOUTS/argmax-oss-swift/LICENSE"
    printf '\n%s\n\n' "$RULE"
    cat "$CHECKOUTS/argmax-oss-swift/NOTICES"
} > "$LICENSES/WhisperKit.txt"
{
    cat "$CHECKOUTS/FluidAudio/LICENSE"
    for file in "$CHECKOUTS/FluidAudio/ThirdPartyLicenses/"*; do
        printf '\n%s\nInside FluidAudio: %s\n\n' "$RULE" "$(basename "$file")"
        cat "$file"
    done
} > "$LICENSES/FluidAudio.txt"
echo "    licenses: $(ls "$LICENSES" | wc -l | tr -d ' ') components"

# The speaker-names model (Qwen3-4B, 2.5 GB) is NOT in the app: the app downloads it once into
# ~/Library/Application Support/Typed Up/models/ (NameModelSetup). A developer who already has it
# from fetch-name-model.sh gets it put there now, so the app doesn't download it again: cloned,
# not copied (APFS) — instant, no extra disk. The app checks its sha256 at its next launch.
NAME_MODEL="$ROOT/.build/models/Qwen3-4B-Q4_K_M.gguf"
SUPPORT="$HOME/Library/Application Support/Typed Up"
FORMER_SUPPORT="$HOME/Library/Application Support/Recorder"
INSTALLED_DIR="$SUPPORT/models/Qwen/Qwen3-4B-GGUF"
if [[ "$APP_OUT" != "$ROOT" ]]; then
    : # a bundle built elsewhere (a release): nothing on this Mac is arranged for it
elif [[ -f "$INSTALLED_DIR/Qwen3-4B-Q4_K_M.gguf" ]]; then
    echo "    name model: already in the app's folder"
elif [[ ! -d "$SUPPORT" && -d "$FORMER_SUPPORT" ]]; then
    # This Mac ran the app under its old name. At its first launch the app moves that folder, the
    # model in it included, to the new name — into a place that must not exist yet. Don't make it.
    echo "    name model: comes over with the old Recorder folder at the app's first launch"
elif [[ -f "$NAME_MODEL" && -f "$NAME_MODEL.ok" ]]; then
    mkdir -p "$INSTALLED_DIR"
    cp -c "$NAME_MODEL" "$INSTALLED_DIR/" 2>/dev/null || cp "$NAME_MODEL" "$INSTALLED_DIR/"
    echo "    name model: put the copy from .build/models into the app's folder ($(du -h "$NAME_MODEL" | cut -f1))"
else
    echo "    name model: the app will download it at its first launch (2.5 GB)"
fi

# The build under the old name, from before 2026-11-11: gone, so that nobody opens it by mistake
# (it would start with an empty list in a new "Recorder" folder). Not while it is running.
OLD_APP="$ROOT/Recorder.app"
if [[ "$APP_OUT" == "$ROOT" && -d "$OLD_APP" ]]; then
    if pgrep -x Recorder >/dev/null; then
        echo "    Recorder.app (the old name) is running — left in place. Quit it, then open \"$APP_NAME.app\""
    else
        rm -rf "${OLD_APP:?}"
        echo "    removed Recorder.app (the build under the old name)"
    fi
fi

echo "==> codesign"
# Prefer a stable self-signed identity so TCC permission grants persist across rebuilds; fall back
# to ad-hoc if it isn't present. The certificate keeps the name it was made with, "Recorder Dev".
SIGN_IDENTITY="${SIGN_IDENTITY:-Recorder Dev}"

# The hardened runtime, always: Apple's notary service takes nothing without it, and the build
# that is run every day must be the one that will be given out. Under it macOS refuses the
# microphone — without asking — to an app that does not carry the audio-input entitlement
# (Scripts/TypedUp.entitlements). Nothing else is asked for: the sound of a call comes through a
# Core Audio tap (and the screen's video through ScreenCaptureKit), which need the user's
# permission and no entitlement.
# The build run from the repository is signed exactly as a release is. It gets no get-task-allow
# (the entitlement of a build made for a debugger; the notary service refuses it): the system's
# tools used here — footprint, vmmap, heap, sample — work on the app without it (tried
# 2026-11-11); only a debugger and the full output of `leaks` would need it.
ENTITLEMENTS="$ROOT/Scripts/TypedUp.entitlements"
# A secure timestamp is asked for only with a Developer ID (the notary service wants one; it is
# a request to Apple's server). The certificate made here needs none.
TIMESTAMP="--timestamp=none"
[[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]] && TIMESTAMP="--timestamp"
# No --deep: the bundle holds one program. Code added beside it later (a framework, a helper) is
# to be signed by itself, before the bundle — Scripts/release.sh refuses a release where any
# program inside is not signed with the hardened runtime.
sign() { codesign --force --options runtime "$TIMESTAMP" --entitlements "$ENTITLEMENTS" --sign "$1" "$APP"; }

if sign "$SIGN_IDENTITY" 2>/dev/null; then
    echo "signed with: $SIGN_IDENTITY (stable), hardened runtime"
elif [[ -n "$RELEASE_VERSION" ]]; then
    # An ad-hoc signature is a different one with every build: a copy signed so could not be
    # updated (the updater takes only what its own signer signed) and would lose its permissions.
    echo "error: can't sign with \"$SIGN_IDENTITY\" — a release is not signed ad-hoc" >&2
    exit 1
else
    echo "\"$SIGN_IDENTITY\" not available — using ad-hoc (permissions will reset each build)"
    sign -
fi

echo ""
echo "Done: $APP"
echo "Launch with:  open \"$APP\""
