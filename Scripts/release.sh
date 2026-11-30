#!/usr/bin/env bash
#
# One command from a clean, pushed main to the files of a release:
#
#   bash Scripts/release.sh 1.0.1 --notes "What changed, in words for people."
#
# It builds the app as a release, makes sure the build starts and is signed, packs it twice — a
# disk image for the site (people download it) and a zip for the updater (installed copies
# download it) — and writes the signed list of releases. What comes out is the folder the update
# site serves, to be uploaded as it is:
#
#   dist/site/releases.txt          the signed list (Sources/RecorderLogic/ReleaseFeed.swift)
#   dist/site/TypedUp-1.0.1.zip     the update
#   dist/site/TypedUp-1.0.1.dmg     the download
#   dist/site/TypedUp.dmg           the same, under the name the site's button points at
#
# The upload is the next command: bash Scripts/publish.sh (the site and these files, together).
#
# The list is signed with the release key from the login Keychain (Scripts/release-key.sh).
#
# What goes out to people is signed with a Developer ID certificate and checked by Apple
# (notarized), so that a Mac other than ours opens it without a way round. The certificate is taken
# from the login Keychain by itself (or named: SIGN_IDENTITY="Developer ID Application: … (TEAM)");
# the credentials for Apple's notary service are the Keychain profile "typedup-notary" (or
# NOTARY_PROFILE). What this Mac has of the two, and what to do about what it lacks:
#
#   bash Scripts/apple-signing.sh check
#
# With such a certificate the app is sent to Apple and gets its ticket stapled BEFORE it is packed
# — the zip and the disk image hold the stapled app — and the disk image is signed, sent and
# stapled too. A release without a Developer ID is refused; a test release is signed with whatever
# SIGN_IDENTITY names (by default the certificate made here) and then sent nowhere.
#
# For our own teams, while there is no Developer ID (decided 2026-11-26):
#
#   bash Scripts/release.sh 1.0.0 --self-signed --notes "…"
#
# signs with the certificate made here ("Recorder Dev") and asks Apple nothing: each person opens
# it once by System Settings → Privacy & Security → Open Anyway, and then it updates itself. Every
# such release must be signed with that same certificate — the copies given out update only to
# one signed like them; a Developer ID release later reaches them only by a new install.
#
# A test release, to try the updater without touching anything real:
#
#   bash Scripts/release.sh 9.0.1 --test --build 9001 [--out DIR] [--fail-at-launch exit|hang]
#
# builds from the tree as it is, with the build number given; signs the list with a throwaway key
# kept in DIR (default dist-test) and makes that one bundle trust it; makes no tag.
# --fail-at-launch: a release that answers --version and then quits (exit) or never finishes
# starting (hang) — to see the updater put the previous version back.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '3,50p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

VERSION="${1:-}"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || usage
shift
NOTES=""; TEST=0; SELF=0; OUT=""; BUILD=""; FAIL=""
while (( $# )); do
    case "$1" in
        --notes) NOTES="${2:-}"; shift 2 ;;
        --test)  TEST=1; shift ;;
        --self-signed) SELF=1; shift ;;
        --out)   OUT="${2:-}"; shift 2 ;;
        --build) BUILD="${2:-}"; shift 2 ;;
        --fail-at-launch) FAIL="${2:-}"; shift 2 ;;
        *) usage ;;
    esac
done
if (( TEST )); then
    OUT="${OUT:-$ROOT/dist-test}"
else
    [[ -z "$BUILD" && -z "$OUT" && -z "$FAIL" ]] || die "--build, --out and --fail-at-launch are for test releases (--test)"
    OUT="$ROOT/dist"
fi
SITE="$OUT/site"
LIST="$SITE/releases.txt"

# --- Who signs, and whether Apple is asked --------------------------------------------------------
# Decided 2026-11-11: people get the app only with Apple's signature. So a release takes the
# Developer ID certificate of this Mac, and there is no release without one — unless it is asked
# for by name (--self-signed, 2026-11-26: our own teams, before the Apple account).
developer_ids() {
    security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | sort -u
}
if [[ -z "${SIGN_IDENTITY:-}" ]] && (( ! TEST && ! SELF )); then
    FOUND="$(developer_ids)"
    [[ -n "$FOUND" ]] || die "a release is signed with a Developer ID certificate, and this Mac's Keychain has none:  bash Scripts/apple-signing.sh check"
    [[ "$(grep -c . <<<"$FOUND")" -eq 1 ]] || die "more than one Developer ID certificate here — name one in SIGN_IDENTITY:
$FOUND"
    SIGN_IDENTITY="$FOUND"
fi
APPLE=0
[[ "${SIGN_IDENTITY:-}" == "Developer ID Application:"* ]] && APPLE=1
(( TEST || APPLE || SELF )) || die "a release is signed with a Developer ID certificate, not with \"$SIGN_IDENTITY\""
# Self-signed is the certificate made here and no other: the copies given out update only to a
# release signed like them.
(( ! SELF || APPLE )) || [[ "${SIGN_IDENTITY:-Recorder Dev}" == "Recorder Dev" ]] \
    || die "--self-signed signs with \"Recorder Dev\", not with \"$SIGN_IDENTITY\""
NOTARY_PROFILE="${NOTARY_PROFILE:-typedup-notary}"
if (( APPLE )); then
    # Asked now, before a long build: do the stored credentials open Apple's notary service?
    xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
        || die "Apple's notary service does not take the credentials stored as \"$NOTARY_PROFILE\":  bash Scripts/apple-signing.sh check"
fi

tool() { "$TOOL" "$@"; }
echo "==> release-tool"
swift build -c release --product release-tool >/dev/null
TOOL="$(swift build -c release --show-bin-path)/release-tool"

# --- What is being released, and with which key -------------------------------------------------
TRUSTED="$(mktemp)"   # the public keys the new build will carry
# However this ends: the temporary files go, and so does the built bundle — the zip and the disk
# image hold it. A second copy of the app left on this Mac, newer than the one in use, is what
# macOS may open the next time it starts the app by its system name: it registers every copy.
DONE=0
cleanup() {
    rm -rf "${TRUSTED:?}" "${UNPACKED:-/nonexistent}" "${BEFORE:-/nonexistent}" "${STAGE:-/nonexistent}" "${SENT:-/nonexistent}"
    # A release that stopped half-way leaves no files of its own: the list does not name them.
    (( DONE )) || rm -f "${ZIP:-/nonexistent}" "${DMG:-/nonexistent}"
    if [[ -n "${WORK:-}" && -d "$WORK" ]]; then
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$WORK/Typed Up.app" >/dev/null 2>&1 || true
        rm -rf "${WORK:?}"
    fi
}
trap cleanup EXIT
cp "$ROOT/Resources/release-keys.txt" "$TRUSTED"
if (( TEST )); then
    mkdir -p "$OUT"
    KEY_FILE="$OUT/test-key"
    if [[ ! -f "$KEY_FILE" ]]; then
        ( umask 077; tool keygen > "$KEY_FILE" )
    fi
    RELEASE_KEY="$(awk '$1 == "private" { print $2 }' "$KEY_FILE")"
    EXTRA_RELEASE_KEY="$(awk '$1 == "public" { print $2 }' "$KEY_FILE")"
    echo "$EXTRA_RELEASE_KEY" >> "$TRUSTED"
else
    # A release is exactly what is on GitHub's main: anyone can see what went out.
    [[ "$(git rev-parse --abbrev-ref HEAD)" == "main" ]] || die "a release is made from main"
    [[ -z "$(git status --porcelain)" ]] || die "there are uncommitted changes"
    git fetch -q origin main || die "can't reach GitHub to compare main with it"
    [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || die "main here is not main on GitHub (pull or push first)"
    git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null && die "v$VERSION has been released already (the tag exists)"
    # The check of the signature below needs the last release's files. A folder that has not seen the
    # releases already out (another Mac, a fresh clone) would let one signed by another certificate
    # through — and the copies given out would never update again.
    if (( ! APPLE )) && [[ ! -f "$LIST" ]]; then
        SERVED_LIST="$(sed -n 's|.*releaseList = URL(string: "\([^"]*\)").*|\1|p' Sources/RecorderLogic/AppPaths.swift)"
        SERVED_CODE="$(curl -s -o /dev/null -w '%{http_code}' "$SERVED_LIST" || true)"
        [[ "$SERVED_CODE" == 404 ]] || die "releases are out at $SERVED_LIST (it answers $SERVED_CODE), but not in $SITE: a release not signed by Apple is made on the Mac that made the last one"
    fi
    RELEASE_KEY="$(security find-generic-password -a typedup -s app.typedup.release-key -w 2>/dev/null)" \
        || die "no release key in the Keychain of this Mac:  bash Scripts/release-key.sh make  (or import)"
    EXTRA_RELEASE_KEY=""
fi
# The build number is the count of commits: it grows with every release, and the app only ever
# moves up by it.
# The public repository started on 2026-11-30 with one commit; releases before it went up to build 153.
BUILD_BASE=200
BUILD="${BUILD:-$(( BUILD_BASE + $(git rev-list --count HEAD) ))}"
[[ "$BUILD" =~ ^[0-9]+$ ]] || die "the build number must be a number: $BUILD"
# What the last list offers must be below this build, or no installed copy would move to it.
if [[ -f "$LIST" ]]; then
    LAST="$(tool verify "$LIST" --keys "$TRUSTED" | sed -n '1s/^[^(]*(\([0-9]*\)).*/\1/p')" \
        || die "the list from the last release ($LIST) does not open with the keys of this build"
    [[ -n "$LAST" && "$BUILD" -gt "$LAST" ]] || die "build $BUILD is not above the last released one ($LAST)"
fi
mkdir -p "$SITE"
OUT="$(cd "$OUT" && pwd)"

# --- Build ---------------------------------------------------------------------------------------
WORK="$OUT/$VERSION"
rm -rf "${WORK:?}"
[[ -z "$FAIL" || "$FAIL" == "exit" || "$FAIL" == "hang" ]] || die "--fail-at-launch takes exit or hang"
APP_OUT="$WORK" RELEASE_VERSION="$VERSION" BUILD_NUMBER="$BUILD" EXTRA_RELEASE_KEY="$EXTRA_RELEASE_KEY" \
    DEV_FAIL_AT_LAUNCH="$FAIL" TEST_RELEASE="$( (( TEST )) && echo 1 || true )" SIGN_IDENTITY="${SIGN_IDENTITY:-}" \
    bash "$ROOT/Scripts/build-app.sh" release
APP="$WORK/Typed Up.app"
BINARY="Contents/MacOS/TypedUp"
KEYS="$APP/Contents/Resources/release-keys.txt"

echo "==> checking the build"
# It starts and knows what it is. A bundle that cannot even do that must not go out: the copies
# that installed it could not be reached by the next update.
expect_version() { # bundle
    local says
    says="$("$1/$BINARY" --version)" || die "the build does not start: $1"
    [[ "$says" == "Typed Up $VERSION ($BUILD)" ]] || die "the build says \"$says\", not \"Typed Up $VERSION ($BUILD)\""
}
requirement() { codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'; }
expect_version "$APP"
codesign --verify --deep --strict "$APP" || die "the signature does not verify"
REQUIREMENT="$(requirement "$APP")"
[[ -n "$REQUIREMENT" && "$REQUIREMENT" != cdhash* ]] || die "the build is signed ad-hoc"
# Not Apple's: signed like the last release, or the copies that have it would never move to this
# one (a Developer ID release is the one change of signature there is, and it is made on purpose).
if (( ! APPLE )) && [[ -f "$LIST" ]]; then
    LAST_ZIP="$SITE/$(python3 -c 'import json, sys
releases = json.loads(open(sys.argv[1]).read().split("\n", 1)[1])["releases"]
print(max(releases, key=lambda r: r["build"])["file"])' "$LIST")"
    [[ -f "$LAST_ZIP" ]] || die "the last release's archive is not in $SITE: can't see how it was signed"
    BEFORE="$(mktemp -d)"
    ditto -x -k "$LAST_ZIP" "$BEFORE"
    [[ "$(requirement "$BEFORE/Typed Up.app")" == "$REQUIREMENT" ]] \
        || die "signed unlike the last release ($(basename "$LAST_ZIP")): the copies that have it would not update to this one"
    rm -rf "${BEFORE:?}"
fi
echo "    starts: Typed Up $VERSION ($BUILD); signed: $REQUIREMENT"
# What Apple's notary service will look at, checked here first — and what the microphone needs:
# every program in the bundle signed with the hardened runtime; the main one carrying the
# audio-input entitlement (without it macOS refuses the microphone without asking) and not
# get-task-allow (a build for the debugger; the notary service refuses it).
check_hardened() { # bundle
    local file flags entitlements
    while IFS= read -r file; do
        file -b "$file" | grep -q "Mach-O" || continue
        flags="$(codesign -dv "$file" 2>&1 | sed -n 's/.*flags=0x[0-9a-f]*(\(.*\)).*/\1/p')"
        [[ ",$flags," == *",runtime,"* ]] || die "not signed with the hardened runtime: $file"
    done < <(find "$1" -type f)
    entitlements="$(codesign -d --entitlements - --xml "$1" 2>/dev/null | tr -d ' \n\t')"
    [[ "$entitlements" == *"<key>com.apple.security.device.audio-input</key><true/>"* ]] \
        || die "no microphone entitlement in the signature (Scripts/TypedUp.entitlements)"
    [[ "$entitlements" != *"get-task-allow"* ]] || die "get-task-allow in a release"
}
check_hardened "$APP"
echo "    hardened runtime; entitlements: microphone"
# Sold or not: a copy with no product set (Sources/RecorderLogic/License.swift, Store) has no trial.
echo "    $("$APP/$BINARY" --store)"

# --- Apple's check (notarization) ------------------------------------------------------------------
# Sends a file to Apple's notary service and waits for the verdict. Anything but "Accepted" stops
# the release, with what the service said and its log of what it found.
notarize() { # file, what it is called in the messages
    local answer id status
    answer="$(mktemp)"
    # An hour at most: the service usually answers in minutes, and a release must not hang for ever.
    if ! xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --timeout 1h --output-format json > "$answer" 2> "$answer.err"; then
        cat "$answer" "$answer.err" >&2; rm -f "$answer" "$answer.err"
        die "$2 could not be sent to Apple's notary service"
    fi
    id="$(plutil -extract id raw -o - "$answer" 2>/dev/null || true)"
    status="$(plutil -extract status raw -o - "$answer" 2>/dev/null || true)"
    if [[ "$status" != "Accepted" ]]; then
        cat "$answer" "$answer.err" >&2; rm -f "$answer" "$answer.err"
        [[ -z "$id" ]] || xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        die "Apple's notary service did not accept $2 (it says: ${status:-nothing that can be read})"
    fi
    rm -f "$answer" "$answer.err"
    echo "    Apple accepted $2 ($id)"
}
# What a Mac that has never seen the app will say when it is opened there.
gatekeeper() { # what to ask about (spctl's own arguments), then the file
    local says file="${!#}"
    says="$(spctl --assess -vv "$@" 2>&1)" || { echo "$says" >&2; die "Gatekeeper would not open $(basename "$file")"; }
    [[ "$says" == *"Notarized Developer ID"* ]] || { echo "$says" >&2; die "Gatekeeper does not see $(basename "$file") as notarized"; }
}
if (( APPLE )); then
    echo "==> Apple's check of the app"
    SENT="$(mktemp -d)"
    ditto -c -k --keepParent "$APP" "$SENT/TypedUp.zip"
    notarize "$SENT/TypedUp.zip" "the app"
    # The ticket goes into the bundle itself: a Mac with no network at that moment still opens it.
    xcrun stapler staple -q "$APP" || die "the ticket could not be stapled to the app"
    xcrun stapler validate -q "$APP" || die "the ticket stapled to the app does not validate"
    codesign --verify --deep --strict "$APP" || die "the signature does not verify after stapling"
    gatekeeper --type execute "$APP"
    echo "    stapled; Gatekeeper: Notarized Developer ID"
fi

# --- Pack ----------------------------------------------------------------------------------------
echo "==> packing"
ZIP="$SITE/TypedUp-$VERSION.zip"
DMG="$SITE/TypedUp-$VERSION.dmg"
rm -f "$ZIP" "$DMG"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
# The zip, taken the way the updater takes it: unpacked, it must be the same signed app.
UNPACKED="$(mktemp -d)"
ditto -x -k "$ZIP" "$UNPACKED"
codesign --verify --deep --strict "$UNPACKED/Typed Up.app" || die "the app in the zip does not verify"
[[ "$(requirement "$UNPACKED/Typed Up.app")" == "$REQUIREMENT" ]] || die "the app in the zip is signed differently"
expect_version "$UNPACKED/Typed Up.app"
check_hardened "$UNPACKED/Typed Up.app"
if (( APPLE )); then
    xcrun stapler validate -q "$UNPACKED/Typed Up.app" || die "the app in the zip has lost its ticket"
fi

# The disk image: the app and a shortcut to Applications to drag it onto.
STAGE="$(mktemp -d)"
ditto "$APP" "$STAGE/Typed Up.app"
ln -s /Applications "$STAGE/Applications"
# `diskutil image` where there is one (macOS 26+: there `hdiutil create` is on its way out), else
# hdiutil. UDZO either way: the format every macOS opens.
diskutil image create from --format UDZO --volumeName "Typed Up" "$STAGE" "$DMG" >/dev/null 2>&1 \
    || hdiutil create -quiet -volname "Typed Up" -srcfolder "$STAGE" -format UDZO -ov "$DMG"
{ hdiutil verify -quiet "$DMG" 2>/dev/null || diskutil image info "$DMG" >/dev/null 2>&1; } || die "the disk image does not verify"
if (( APPLE )); then
    echo "==> Apple's check of the disk image"
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG" || die "the disk image could not be signed"
    notarize "$DMG" "the disk image"
    xcrun stapler staple -q "$DMG" || die "the ticket could not be stapled to the disk image"
    xcrun stapler validate -q "$DMG" || die "the ticket stapled to the disk image does not validate"
    gatekeeper --type open --context context:primary-signature "$DMG"
    echo "    stapled; Gatekeeper: Notarized Developer ID"
fi
# Under the name the site's button points at — a copy made after the ticket is in.
cp "$DMG" "$SITE/TypedUp.dmg"

# --- The signed list, last: it must never point at a file that is not there ----------------------
echo "==> the list of releases"
MINIMUM="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist")"
TYPEDUP_RELEASE_KEY="$RELEASE_KEY" tool list --version "$VERSION" --build "$BUILD" --archive "$ZIP" \
    --minimum-system "$MINIMUM" --notes "$NOTES" --keys "$KEYS" --out "$LIST" | sed 's/^/    /'
DONE=1

# (The built bundle is not kept — `cleanup`, at the end.)

if (( ! TEST )); then
    git tag -a "v$VERSION" -m "Typed Up $VERSION ($BUILD)"
fi

size() { du -h "$1" | cut -f1 | tr -d ' '; }
echo ""
echo "Typed Up $VERSION ($BUILD)$( (( TEST )) && echo ' — a TEST release, signed with a throwaway key')"
if (( APPLE )); then
    echo "  signed: $SIGN_IDENTITY — notarized by Apple, tickets stapled to the app and the disk image"
else
    echo "  signed: ${SIGN_IDENTITY:-Recorder Dev} — NOT Apple's: a Mac other than ours will not open it without a way round"
fi
echo "  $SITE/"
echo "    releases.txt            the signed list"
echo "    TypedUp-$VERSION.zip      $(size "$ZIP")   the update"
echo "    TypedUp-$VERSION.dmg      $(size "$DMG")   the download (also as TypedUp.dmg)"
if (( ! TEST )); then
    echo "  Next: bash Scripts/publish.sh (the site and this folder, together), then  git push origin v$VERSION"
    echo "  The site: \"notarized\" in Site/site.json is to be true from the first notarized release on."
fi
