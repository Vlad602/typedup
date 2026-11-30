#!/usr/bin/env bash
#
# What a release needs from Apple, and whether this Mac has it (Scripts/release.sh uses both):
#
#   bash Scripts/apple-signing.sh check
#
#   1. A "Developer ID Application" certificate, with its private key, in the login Keychain —
#      the app and the disk image are signed with it. It comes with a paid membership of the
#      Apple Developer Program; the usual ways to make one are Xcode (Settings → Accounts → the
#      account → Manage Certificates → + → Developer ID Application) and the developer site
#      (Certificates → + → Developer ID Application, with a request made in Keychain Access).
#      Only the account's holder can make it. The private key never leaves the Keychain.
#   2. Credentials for Apple's notary service, kept in the Keychain as the profile
#      "typedup-notary" (or the name in NOTARY_PROFILE): an Apple ID, the team, and an
#      app-specific password made at account.apple.com. They are stored by their owner, in their
#      own Terminal — the password is typed there and nowhere else:
#          xcrun notarytool store-credentials typedup-notary --apple-id APPLE-ID --team-id TEAM
#
# Changes nothing. Asks the network one thing: whether the notary service takes the credentials.
#
set -uo pipefail

PROFILE="${NOTARY_PROFILE:-typedup-notary}"
missing=0
say() { printf '%-28s%s\n' "$1" "$2"; }
todo() { printf '    → %s\n' "$@"; }

case "${1:-}" in
check) ;;
*) sed -n '3,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac

# 1. The certificate.
IDS="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | sort -u)"
TEAM=""
if [[ -z "$IDS" ]]; then
    say "Developer ID certificate:" "none in the Keychain"
    todo "A paid membership of the Apple Developer Program first (developer.apple.com/programs, \$99 a year)." \
         "Then make a \"Developer ID Application\" certificate on this Mac: in Xcode, Settings → Accounts →" \
         "the account → Manage Certificates → + → Developer ID Application; or on the developer site." \
         "Run this again to see that it is there."
    missing=$((missing + 1))
elif [[ "$(grep -c . <<<"$IDS")" -gt 1 ]]; then
    say "Developer ID certificate:" "more than one — a release needs SIGN_IDENTITY to name one:"
    sed 's/^/    /' <<<"$IDS"
else
    TEAM="$(sed -n 's/.*(\([A-Z0-9]*\))$/\1/p' <<<"$IDS")"
    UNTIL="$(security find-certificate -c "$IDS" -p 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
    say "Developer ID certificate:" "$IDS${UNTIL:+ — valid until $UNTIL}"
fi

# 2. The notary credentials: is there such a profile, and does the service take it?
ANSWER="$(xcrun notarytool history --keychain-profile "$PROFILE" 2>&1)"
if [[ $? -eq 0 ]]; then
    say "Notary credentials:" "profile \"$PROFILE\" — Apple's notary service takes it"
else
    if grep -q "No Keychain password item found" <<<"$ANSWER"; then
        say "Notary credentials:" "no profile \"$PROFILE\" in the Keychain"
    else
        say "Notary credentials:" "profile \"$PROFILE\" is there, but the notary service refused it:"
        sed 's/^/    /' <<<"$ANSWER" | head -5
    fi
    todo "An app-specific password: account.apple.com → Sign-In and Security → App-Specific Passwords." \
         "Then, in your own Terminal (it asks for that password; it is kept in the Keychain):" \
         "    xcrun notarytool store-credentials $PROFILE --apple-id YOUR-APPLE-ID --team-id ${TEAM:-TEAM}"
    [[ -n "$TEAM" ]] || todo "(TEAM is the ten characters in brackets at the end of the certificate's name.)"
    missing=$((missing + 1))
fi

# 3. The tools.
if xcrun --find notarytool >/dev/null 2>&1 && xcrun --find stapler >/dev/null 2>&1; then
    say "Tools:" "notarytool and stapler — found"
else
    say "Tools:" "notarytool or stapler not found"
    todo "They come with Xcode (the Command Line Tools alone do not have them)."
    missing=$((missing + 1))
fi

echo
if (( missing )); then
    echo "Not ready for a release: $missing thing(s) missing."
    exit 1
fi
echo "Ready: bash Scripts/release.sh VERSION --notes \"…\"  signs with this certificate and has Apple check the result."
