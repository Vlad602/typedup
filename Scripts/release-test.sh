#!/usr/bin/env bash
#
# Tries Scripts/release.sh along the road it takes with a Developer ID certificate — without one,
# and without Apple. The list of certificates, the signing, the notary service, the stapler and
# Gatekeeper are stood in for (Scripts/release-test/); everything else is real: the build, the
# checks of it, the zip, the disk image, the signed list.
#
#   bash Scripts/release-test.sh
#
# One test release that "Apple accepts" — and a look at what came out; then six that stop at each
# thing that can go wrong — and a look at what they leave behind; then releases not signed by Apple,
# one after another; then who may sign a real one.
# A few minutes. Works in a folder of its own: neither dist nor dist-test is touched.
#
# What it cannot show: what the real notary service says about the real build. That is seen the
# first time a release is made with the real certificate (best as a test release:
# SIGN_IDENTITY="Developer ID Application: …" bash Scripts/release.sh 9.0.1 --test --build 9001).
#
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STUBS="$ROOT/Scripts/release-test"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
OUT="$WORK/out"
RECORD="$WORK/asked.txt"
LOG="$WORK/last.log"
export STUB_IDENTITY='Developer ID Application: Typed Up Test (TEST123456)'

/usr/bin/security find-certificate -c "Recorder Dev" >/dev/null 2>&1 \
    || { echo "needs the certificate \"Recorder Dev\" in the Keychain: the stand-in signs with it"; exit 1; }

passed=0; failed=0
ok() { passed=$((passed + 1)); echo "  ok    $1"; }
no() { failed=$((failed + 1)); echo "  FAIL  $1"; }
check() { if eval "$2"; then ok "$1"; else no "$1"; fi; }

# release VERSION BUILD [NAME=VALUE …] — a test release with the stand-ins ahead of the real tools.
release() {
    local version="$1" build="$2"; shift 2
    : > "$RECORD"
    env PATH="$STUBS:$PATH" STUB_RECORD="$RECORD" SIGN_IDENTITY="$STUB_IDENTITY" "$@" \
        bash "$ROOT/Scripts/release.sh" "$version" --test --build "$build" --out "$OUT" > "$LOG" 2>&1
}
line() { grep -n -m1 -- "$1" "$RECORD" | cut -d: -f1; }   # where in what was asked this comes first

echo "A release that Apple accepts"
release 9.0.1 9001; code=$?
check "the release is made" "[[ $code -eq 0 ]]"
[[ $code -eq 0 ]] || { tail -5 "$LOG"; }
SITE="$OUT/site"
check "the credentials are asked about before anything is built" "[[ \"\$(line 'notarytool history')\" -eq 1 ]]"
check "the app is sent, then stapled, then packed; the disk image is signed, sent and stapled after it" \
      "[[ \"\$(line 'notarytool submit TypedUp.zip')\" -lt \"\$(line 'stapler staple Typed Up.app')\" \
       && \"\$(line 'stapler staple Typed Up.app')\" -lt \"\$(line 'codesign --force --timestamp')\" \
       && \"\$(line 'codesign --force --timestamp')\" -lt \"\$(line 'notarytool submit TypedUp-9.0.1.dmg')\" \
       && \"\$(line 'notarytool submit TypedUp-9.0.1.dmg')\" -lt \"\$(line 'stapler staple TypedUp-9.0.1.dmg')\" ]]"
check "Gatekeeper is asked about the app and about the disk image" \
      "grep -q -- '--type execute' \"$RECORD\" && grep -q -- '--type open' \"$RECORD\""
UNPACKED="$WORK/unpacked"; mkdir -p "$UNPACKED"; ditto -x -k "$SITE/TypedUp-9.0.1.zip" "$UNPACKED" 2>/dev/null
check "the app in the zip carries the ticket" "[[ -f \"$UNPACKED/Typed Up.app/Contents/CodeResources\" ]]"
check "…and its signature verifies with the ticket in it" "/usr/bin/codesign --verify --deep --strict \"$UNPACKED/Typed Up.app\" 2>/dev/null"
check "the ticket in the unpacked app is looked at" "[[ \"\$(grep -c 'stapler validate Typed Up.app' \"$RECORD\")\" -eq 2 ]]"
check "the disk image is signed" "/usr/bin/codesign -dv \"$SITE/TypedUp-9.0.1.dmg\" 2>/dev/null"
check "TypedUp.dmg is the stapled image" "cmp -s \"$SITE/TypedUp-9.0.1.dmg\" \"$SITE/TypedUp.dmg\""
check "the list names the zip as it is at the end" \
      "grep -q \"\$(shasum -a 256 \"$SITE/TypedUp-9.0.1.zip\" | cut -d' ' -f1)\" \"$SITE/releases.txt\""
check "the built bundle is not left behind" "[[ ! -e \"$OUT/9.0.1\" ]]"
LIST_BEFORE="$(shasum -a 256 "$SITE/releases.txt" | cut -d' ' -f1)"

# stops NAME=VALUE "what goes wrong" "what the release must say"
stops() {
    echo "$2"
    release 9.0.2 9002 "$1"; local code=$?
    check "the release stops" "[[ $code -ne 0 ]]"
    check "it says why: $3" "grep -q -- \"$3\" \"$LOG\""
    check "nothing of it is left: no bundle, no files, the list as it was" \
          "[[ ! -e \"$OUT/9.0.2\" && -z \"\$(ls \"$SITE\" | grep '9\\.0\\.2')\" \
           && \"\$(shasum -a 256 \"$SITE/releases.txt\" | cut -d' ' -f1)\" == \"$LIST_BEFORE\" ]] \
           && cmp -s \"$SITE/TypedUp-9.0.1.dmg\" \"$SITE/TypedUp.dmg\""
}
stops STUB_NO_CREDENTIALS=1     "The notary service does not take the credentials"  "does not take the credentials"
check "…and nothing was built for it" "! grep -q 'codesign' \"$RECORD\""
stops STUB_SUBMIT_FAILS=1       "The app cannot be sent"                            "could not be sent to Apple"
stops STUB_STATUS=Invalid       "Apple does not accept the app"                     "did not accept the app (it says: Invalid)"
check "…and the service's log of what it found is shown" "grep -q 'a made-up finding' \"$LOG\""
stops STUB_STAPLE_FAILS=1       "The ticket cannot be stapled"                      "could not be stapled to the app"
stops STUB_GATEKEEPER_REJECTS=1 "Gatekeeper would not open the app"                 "Gatekeeper would not open"
stops STUB_DMG_STATUS=Invalid   "Apple does not accept the disk image"              "did not accept the disk image"

# Not signed by Apple, a release must be signed like the last one: the copies that have it update
# only to such a one. Real tools here, the certificate made on this Mac.
SELF_OUT="$WORK/self"
self() { env SIGN_IDENTITY="Recorder Dev" bash "$ROOT/Scripts/release.sh" "$1" --test --build "$2" --out "$SELF_OUT" > "$LOG" 2>&1; }
echo "Releases not signed by Apple, one after another"
self 9.1.1 9101 && self 9.1.2 9102; code=$?
check "the second, signed like the first, is made" "[[ $code -eq 0 ]]"
# The last one as if another certificate had signed it: the same app, signed ad-hoc.
RESIGNED="$WORK/resigned"; mkdir -p "$RESIGNED"
ditto -x -k "$SELF_OUT/site/TypedUp-9.1.2.zip" "$RESIGNED"
/usr/bin/codesign --force --deep --sign - "$RESIGNED/Typed Up.app" 2>/dev/null
ditto -c -k --sequesterRsrc --keepParent "$RESIGNED/Typed Up.app" "$SELF_OUT/site/TypedUp-9.1.2.zip"
self 9.1.3 9103; code=$?
check "the next one, after one signed otherwise, stops" "[[ $code -ne 0 ]]"
check "it says why: signed unlike the last release" "grep -q 'signed unlike the last release' \"$LOG\""

# Who may sign a real release. It is not made here: with no repository to look at, it stops at the
# first look at main — after the question of the certificate, which is what is tried.
real() { : > "$RECORD"; env PATH="$STUBS:$PATH" STUB_RECORD="$RECORD" SIGN_IDENTITY="${SIGN:-Recorder Dev}" \
    GIT_DIR="$WORK/no-repository" bash "$ROOT/Scripts/release.sh" 9.0.3 "$@" > "$LOG" 2>&1; }
echo "A real release signed with the certificate made here"
real
check "is refused without --self-signed" "grep -q 'a release is signed with a Developer ID certificate' \"$LOG\""
real --self-signed
check "goes on with --self-signed" "grep -q 'a release is made from main' \"$LOG\""
check "…and asks Apple nothing" "! grep -q 'notarytool' \"$RECORD\""
SIGN="Someone Else" real --self-signed
check "…but only with \"Recorder Dev\"" "grep -q 'self-signed signs with' \"$LOG\""

echo
echo "$passed passed, $failed failed"
(( failed == 0 ))
