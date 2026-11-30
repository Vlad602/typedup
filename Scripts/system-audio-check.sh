#!/usr/bin/env bash
#
# What does Typed Up do with each answer to macOS's question about system audio: "Allow",
# "Don't Allow", and switching it on later in System Settings?
#
# The other side of a call is recorded through a Core Audio tap, under the permission macOS lists
# as "System Audio Recording Only" (PRD/plans/tap-recording.md). Typed Up on this Mac has its
# answer already, and that must stay. So this builds the app's program, puts it in a bundle under
# another system name — "Typed Up Check" (app.typedup.check) — signs it the way Typed Up is signed
# and opens it with --system-audio-trial (Sources/Recorder/SystemAudioTrial.swift). To macOS that
# is a program that has never been allowed anything: the Mac of someone who has just downloaded
# Typed Up. The copy runs none of the app — no settings, no data folder, no call detection, no
# microphone — only, every few seconds, the check the welcome sheet runs and the capture a
# recording uses, while afplay plays a tone nobody hears: another program's sound.
# Someone at the Mac answers the question.
#
#   bash Scripts/system-audio-check.sh          # answer "Allow": recorded right away?
#   bash Scripts/system-audio-check.sh          # answer "Don't Allow", then switch "Typed Up Check" on
#                                               # in System Settings → Privacy & Security → Screen &
#                                               # System Audio Recording: does it work without a restart?
#   WAIT=60 bash Scripts/system-audio-check.sh  # how long it goes on (default 180 s)
#
# Exit status: 0 allowed (at once, or after switching on), 1 refused to the end, 2 the check failed.
#
# Nothing of Typed Up is touched — its permissions, settings, recordings, the app in this folder.
# At the end the answer given to the copy is forgotten (the next run asks again, like a first one;
# the copy is gone from System Settings), Launch Services forgets the bundle, and its folder is
# removed. The bundle is built in .build/, not in a temporary folder: tccutil does not find an app
# in one.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ID="app.typedup.check"
NAME="Typed Up Check"
EXECUTABLE="TypedUp"
WAIT="${WAIT:-180}"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

echo "==> swift build --product Recorder"
swift build -c release --product Recorder
BIN="$(swift build -c release --show-bin-path)/Recorder"

WORK="$ROOT/.build/system-audio-check"
APP="$WORK/$NAME.app"
PLAYER=""
forget() {
    tccutil reset AudioCapture "$ID" >/dev/null 2>&1 \
        || echo "    could not forget the answer: tccutil reset AudioCapture $ID" >&2
}
cleanup() {
    [[ -n "$PLAYER" ]] && kill "$PLAYER" 2>/dev/null || true
    [[ -d "$APP" ]] && forget
    "$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
    rm -rf "${WORK:?}"
}
trap cleanup EXIT

rm -rf "${WORK:?}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$EXECUTABLE"
[[ -f "$ROOT/Resources/AppIcon.icns" ]] && cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/"
# Typed Up's own Info.plist — macOS's question shows the app's own explanation — under the other name.
PLIST="$APP/Contents/Info.plist"
cp "$ROOT/Scripts/Info.plist" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $ID" -c "Set :CFBundleName $NAME" \
    -c "Set :CFBundleDisplayName $NAME" -c "Set :LSUIElement true" "$PLIST"

echo "==> codesign (as Typed Up: hardened runtime, the microphone entitlement)"
if ! codesign --force --options runtime --timestamp=none --entitlements "$ROOT/Scripts/TypedUp.entitlements" \
        --sign "Recorder Dev" "$APP" 2>/dev/null; then
    echo "    \"Recorder Dev\" not available — ad-hoc"
    codesign --force --options runtime --timestamp=none --entitlements "$ROOT/Scripts/TypedUp.entitlements" --sign - "$APP"
fi

# A first run, whatever was answered before (tccutil finds the bundle through Launch Services).
"$LSREGISTER" -f "$APP"
forget

# The other program: afplay, started here, with a 25 Hz tone at −50 dB — in the recording, and
# below what ears and a laptop's speakers make out.
python3 - "$WORK/tone.wav" "$((WAIT + 60))" <<'PY'
import math, struct, sys, wave
path, seconds = sys.argv[1], int(sys.argv[2])
rate, level = 48000, 10 ** (-50 / 20)
second = b"".join(struct.pack("<h", round(32767 * level * math.sin(2 * math.pi * 25 * i / rate))) for i in range(rate))
with wave.open(path, "wb") as out:
    out.setnchannels(1); out.setsampwidth(2); out.setframerate(rate)
    for _ in range(seconds):
        out.writeframes(second)
PY
afplay "$WORK/tone.wav" &
PLAYER=$!

REPORT="$WORK/report.txt"
echo "==> opening \"$NAME\": macOS asks whether it may record system audio — answer at the Mac"
open -W -n -g -j "$APP" --args --system-audio-trial "$REPORT" --wait "$WAIT" &
OPENED=$!
shown=0
show_new() {
    [[ -f "$REPORT" ]] || return 0
    local total
    total=$(wc -l < "$REPORT" | tr -d ' ')
    if (( total > shown )); then
        sed -n "$((shown + 1)),${total}p" "$REPORT"
        shown=$total
    fi
}
while kill -0 "$OPENED" 2>/dev/null; do
    show_new
    sleep 1
done
wait "$OPENED" || true
show_new

if grep -q '^[0-9:]*  RESULT: refused — ' "$REPORT" 2>/dev/null; then
    exit 1
elif grep -q 'RESULT: ' "$REPORT" 2>/dev/null; then
    exit 0
fi
echo "the check did not finish (no RESULT line)" >&2
exit 2
