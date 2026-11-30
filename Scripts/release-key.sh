#!/usr/bin/env bash
#
# The key that signs the list of releases (see Sources/RecorderLogic/ReleaseFeed.swift).
#
#   bash Scripts/release-key.sh make      # once: a new key. The private half goes into the login
#                                         # Keychain of this Mac, the public half into
#                                         # Resources/release-keys.txt (commit it).
#   bash Scripts/release-key.sh check     # is the Keychain's key one the app trusts?
#   bash Scripts/release-key.sh export    # PRINTS THE PRIVATE KEY — to put it into a password
#                                         # manager, or to take it to another Mac
#   bash Scripts/release-key.sh import    # reads a private key from standard input into the Keychain
#
# Whoever holds the private key can make every installed copy of the app install what they like.
# It is never written to a file here and never passed as an argument. Lose it, and installed
# copies can no longer be updated — so keep a copy (export) somewhere safe. The app trusts every
# key listed in Resources/release-keys.txt, so a second, spare key can be added there in advance.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEYS="$ROOT/Resources/release-keys.txt"
SERVICE="app.typedup.release-key"
ACCOUNT="typedup"

tool() {
    swift build -c release --product release-tool --package-path "$ROOT" >/dev/null
    "$(swift build -c release --package-path "$ROOT" --show-bin-path)/release-tool" "$@"
}

# The private key from the Keychain, or nothing.
stored() { security find-generic-password -a "$ACCOUNT" -s "$SERVICE" -w 2>/dev/null || true; }

# Into the Keychain through `security -i`, which reads its commands from standard input: the key
# does not show up among the arguments of any process.
store() { # private key
    printf 'add-generic-password -a %s -s %s -l "Typed Up release key" -w %s\n' "$ACCOUNT" "$SERVICE" "$1" \
        | security -i >/dev/null
}

case "${1:-}" in
make)
    if [[ -n "$(stored)" ]]; then
        echo "There is a release key in the Keychain already. Nothing done. (check / export)" >&2
        exit 1
    fi
    PAIR="$(tool keygen)"
    PRIVATE="$(awk '$1 == "private" { print $2 }' <<<"$PAIR")"
    PUBLIC="$(awk '$1 == "public" { print $2 }' <<<"$PAIR")"
    [[ -n "$PRIVATE" && -n "$PUBLIC" ]] || { echo "no key was made" >&2; exit 1; }
    store "$PRIVATE"
    [[ "$(stored)" == "$PRIVATE" ]] || { echo "the key did not get into the Keychain" >&2; exit 1; }
    # The note is the date and nothing else: this file ships inside the app.
    printf '%s   %s\n' "$PUBLIC" "$(date +%F)" >> "$KEYS"
    echo "A new release key is in the login Keychain (\"Typed Up release key\")."
    echo "Its public half is now in Resources/release-keys.txt — commit that file:"
    echo "    $PUBLIC"
    echo "Keep a copy of the private key somewhere safe:  bash Scripts/release-key.sh export"
    ;;
check)
    PRIVATE="$(stored)"
    [[ -n "$PRIVATE" ]] || { echo "No release key in the Keychain of this Mac. (make / import)" >&2; exit 1; }
    PUBLIC="$(TYPEDUP_RELEASE_KEY="$PRIVATE" tool public)"
    if grep -q "^[[:space:]]*$PUBLIC\([[:space:]]\|\$\)" "$KEYS"; then
        echo "ok: the Keychain's key is one the app trusts ($PUBLIC)"
    else
        echo "The Keychain's key ($PUBLIC) is NOT in Resources/release-keys.txt: the app would not take lists signed with it." >&2
        exit 1
    fi
    ;;
export)
    PRIVATE="$(stored)"
    [[ -n "$PRIVATE" ]] || { echo "No release key in the Keychain of this Mac." >&2; exit 1; }
    printf '%s\n' "$PRIVATE"
    ;;
import)
    if [[ -n "$(stored)" ]]; then
        echo "There is a release key in the Keychain already. Nothing done." >&2
        exit 1
    fi
    IFS= read -r PRIVATE
    TYPEDUP_RELEASE_KEY="$PRIVATE" tool public >/dev/null   # refuses anything that is not a key
    store "$PRIVATE"
    echo "The key is in the login Keychain. Now:  bash Scripts/release-key.sh check"
    ;;
*)
    sed -n '3,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit 2
    ;;
esac
