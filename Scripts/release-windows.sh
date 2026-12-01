#!/usr/bin/env bash
#
# A Typed Up for Windows release: the installers GitHub built from main, signed on this Mac with the
# update key, and the list every installed copy asks for — into dist/site/windows/:
#
#   bash Scripts/release-windows.sh --notes "What changed."   # the version: windows/app/src-tauri/tauri.conf.json
#   bash Scripts/publish.sh                                   # then, as for the Mac (the site and both apps' files)
#
# Before it: the new version in tauri.conf.json, merged into main, and the windows workflow green on
# that commit or on an earlier one of main with the same Windows code (what the workflow's `paths`
# name): it builds both installers, and the script takes them from that run.
#
#   bash Scripts/release-windows.sh key make     # once: the update key into the login Keychain
#   bash Scripts/release-windows.sh key export   # PRINTS THE PRIVATE KEY — for the backup of the signing
#   bash Scripts/release-windows.sh key import   # reads one from standard input into the Keychain
#
# A trial release, for checking updates in the test machine (PRD/04-ai-context-map.md, «Windows»):
#
#   bash Scripts/release-windows.sh --test --notes "…"         # first: the throwaway key, for the trial builds
#   bash Scripts/release-windows.sh --test --version 0.1.1 --from <dir with both installers> \
#       --url http://<mac>:<port>/windows --notes "…"         # → dist-test/site/windows/
#
# Whoever holds the private key can make every installed copy install what they like; lose it, and
# installed copies can no longer be updated. It lives in the Keychain, never in a file here or in an
# argument (the signer reads it from its environment).
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
die() { echo "error: $*" >&2; exit 1; }
CONF="windows/app/src-tauri/tauri.conf.json"
SERVICE="app.typedup.windows-update-key"
ACCOUNT="typedup"
TAURI=(npx --yes @tauri-apps/cli@2.12.6)  # the same as the windows workflow

stored() { security find-generic-password -a "$ACCOUNT" -s "$SERVICE" -w 2>/dev/null || true; }
store() { # private key — through `security -i`, so it is in no process's arguments
    printf 'add-generic-password -a %s -s %s -l "Typed Up for Windows update key" -w %s\n' "$ACCOUNT" "$SERVICE" "$1" \
        | security -i >/dev/null
}
# A new key pair in a folder only this user can read: key (private), key.pub. No password — the
# Keychain is what guards it.
keygen() { "${TAURI[@]}" signer generate --ci -p "" -w "$1/key" >/dev/null; }

if [[ "${1:-}" == "key" ]]; then
    case "${2:-}" in
    make)
        [[ -z "$(stored)" ]] || die "there is an update key in the Keychain already (export / import)"
        TMP="$(mktemp -d)"; trap 'rm -rf "${TMP:?}"' EXIT
        keygen "$TMP"
        store "$(cat "$TMP/key")"
        [[ "$(stored)" == "$(cat "$TMP/key")" ]] || die "the key did not get into the Keychain"
        echo "The update key is in the login Keychain (\"Typed Up for Windows update key\")."
        echo "Its public half goes into $CONF, plugins.updater.pubkey:"
        echo "    $(cat "$TMP/key.pub")"
        echo "Keep a copy of the private key with the backup of the signing:  bash Scripts/release-windows.sh key export"
        ;;
    export) [[ -n "$(stored)" ]] || die "no update key in the Keychain"; stored ;;
    import)
        [[ -z "$(stored)" ]] || die "there is an update key in the Keychain already"
        KEY="$(tr -d '[:space:]')"; [[ -n "$KEY" ]] || die "nothing on standard input"
        store "$KEY"; echo "imported" ;;
    *) die "key make | export | import" ;;
    esac
    exit 0
fi

NOTES=""; TEST=0; FROM=""; URL=""; VERSION=""
while (( $# )); do
    case "$1" in
        --notes) NOTES="${2:?--notes needs a value}"; shift 2 ;;
        --test)  TEST=1; shift ;;
        --from)  FROM="${2:?--from needs a value}"; shift 2 ;;
        --url)   URL="${2:?--url needs a value}"; shift 2 ;;
        --version) VERSION="${2:?--version needs a value}"; shift 2 ;;  # trial builds only: theirs is set at build time
        *) die "unknown: $1 (see the top of this file)" ;;
    esac
done
[[ -n "$NOTES" ]] || die "--notes \"what changed\" — the copies show it before they install"

(( TEST )) || [[ -z "$VERSION" ]] || die "--version is for --test: a release's version is the one in $CONF"
[[ -n "$VERSION" ]] || VERSION="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$CONF")"
if (( TEST )); then
    OUT="dist-test/site/windows"
    mkdir -p dist-test && chmod 700 dist-test
    [[ -f dist-test/windows-test-key ]] || {
        T="$(mktemp -d)"; keygen "$T"; mv "$T/key" dist-test/windows-test-key; mv "$T/key.pub" dist-test/windows-test-key.pub; rm -rf "$T"; }
    KEY="$(cat dist-test/windows-test-key)"
    echo "trial key (the trial builds' plugins.updater.pubkey): $(cat dist-test/windows-test-key.pub)"
    # Without installers yet: only the key, which the trial builds need first.
    [[ -n "$FROM" && -n "$URL" ]] || { echo "now build the trial copies with it, then run this again with --from and --url"; exit 0; }
else
    [[ -z "$FROM" && -z "$URL" ]] || die "--from and --url are for --test: a release takes what GitHub built from main"
    OUT="dist/site/windows"
    [[ "$(git rev-parse --abbrev-ref HEAD)" == "main" && -z "$(git status --porcelain)" ]] || die "release from a clean main"
    git fetch -q origin main
    [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || die "main is not what GitHub has: push or pull first"
    git rev-parse -q --verify "refs/tags/windows-v$VERSION" >/dev/null && die "windows-v$VERSION is out already: raise the version in $CONF"
    KEY="$(stored)"; [[ -n "$KEY" ]] || die "no update key in the Keychain:  bash Scripts/release-windows.sh key make  (or import)"
    # The list's address, as the copies have it: the installers go next to it.
    URL="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["plugins"]["updater"]["endpoints"][0].rsplit("/",1)[0])' "$CONF")"
fi

# Not older than what this folder holds already: copies never go back.
if [[ -f "$OUT/latest.json" ]]; then
    python3 -I - "$OUT/latest.json" "$VERSION" <<'EOF' || exit 1
import json, sys
v = lambda s: tuple(int(p) for p in s.lstrip("v").split("."))
had = json.load(open(sys.argv[1]))["version"]
if v(sys.argv[2]) <= v(had):
    sys.exit(f"error: {sys.argv[1]} has {had} already — raise the version")
EOF
fi

WORK="$(mktemp -d)"; trap 'rm -rf "${WORK:?}"' EXIT
if [[ -z "$FROM" ]]; then
    # A run of any commit whose Windows code is HEAD's builds the same installers: after a docs-only
    # commit the workflow does not run (its `paths`), and none is needed.
    IFS=',' read -r -a BUILT_FROM <<< "$(sed -n "s/^ *paths: *\[\(.*\)\]/\1/p" .github/workflows/windows.yml | head -1 | tr -d "'\" ")"
    PATHSPEC=(); for p in "${BUILT_FROM[@]}"; do PATHSPEC+=(":(glob)$p"); done
    # A pathspec that names nothing makes every run look the same: fail closed if the parse went wrong.
    [[ ${#PATHSPEC[@]} -gt 0 ]] && git ls-files -- "${PATHSPEC[@]}" | grep -qx "$CONF" \
        || die "could not read the paths: of .github/workflows/windows.yml (they must cover $CONF)"
    # Only builds of our own main: pushes and hand-started runs. A fork's pull request can carry a
    # branch named main too.
    RUNS="$(gh run list --workflow windows.yml --branch main --status success -L 100 --json databaseId,headSha,event \
        -q '.[] | select(.event == "push" or .event == "workflow_dispatch") | "\(.databaseId) \(.headSha)"')" \
        || die "could not list the windows runs (gh run list --workflow windows.yml)"
    RUN=""
    while read -r id sha; do
        [[ -n "$id" ]] || continue
        if git merge-base --is-ancestor "$sha" HEAD 2>/dev/null && git diff --quiet "$sha" HEAD -- "${PATHSPEC[@]}"; then
            RUN="$id"; echo "==> the installers GitHub built from $(git rev-parse --short "$sha") (the same Windows code as $(git rev-parse --short HEAD))"
            break
        fi
    done <<< "$RUNS"
    [[ -n "$RUN" ]] || die "no green windows run for this Windows code yet (gh run list --workflow windows.yml)"
    gh run download "$RUN" -D "$WORK/run"
    FROM="$WORK/run"
fi
# Tauri names them after productName and the version: a different version means another build.
X64="$(find "$FROM" -name "Typed Up_${VERSION}_x64-setup.exe" | head -1)"
ARM="$(find "$FROM" -name "Typed Up_${VERSION}_arm64-setup.exe" | head -1)"
# A trial may carry one of them (the test machine is Arm64); a release, both.
if (( TEST )); then [[ -f "$X64" || -f "$ARM" ]]; else [[ -f "$X64" && -f "$ARM" ]]; fi \
    || die "no installers of $VERSION for x64 and arm64 in $FROM"

echo "==> signing, and the list"
mkdir -p "$OUT"
rm -f "$OUT"/TypedUp-*-setup.exe "$OUT"/latest.json   # one version up at a time: the list names only it
[[ -f "$X64" ]] && cp "$X64" "$OUT/TypedUp-$VERSION-x64-setup.exe"
[[ -f "$ARM" ]] && cp "$ARM" "$OUT/TypedUp-$VERSION-arm64-setup.exe"
for f in "$OUT"/TypedUp-"$VERSION"-*-setup.exe; do
    # Bound to the version: a copy refuses a list that pairs this file with another number.
    TAURI_SIGNING_PRIVATE_KEY="$KEY" TAURI_SIGNING_PRIVATE_KEY_PASSWORD="" \
        "${TAURI[@]}" signer sign --app-version "$VERSION" "$f" >/dev/null
    [[ -s "$f.sig" ]] || die "no signature for $f"
done
python3 -I - "$OUT" "$VERSION" "$URL" "$NOTES" <<'EOF'
import datetime, json, pathlib, sys
out, version, url, notes = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3].rstrip("/"), sys.argv[4]
platforms = {}
for key, arch in (("windows-x86_64", "x64"), ("windows-aarch64", "arm64")):
    name = f"TypedUp-{version}-{arch}-setup.exe"
    if (out / name).is_file():
        platforms[key] = {"url": f"{url}/{name}", "signature": (out / f"{name}.sig").read_text().strip()}
latest = {
    "version": version,
    "notes": notes,
    "pub_date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "platforms": platforms,
}
(out / "latest.json").write_text(json.dumps(latest, indent=2) + "\n")
EOF
rm -f "$OUT"/*.sig   # inside the list now
# The site's download links: the same installers under names that stay (Site/site.json).
[[ -f "$X64" ]] && cp "$X64" "$OUT/TypedUp-x64-setup.exe"
[[ -f "$ARM" ]] && cp "$ARM" "$OUT/TypedUp-arm64-setup.exe"

(( TEST )) || git tag -a "windows-v$VERSION" -m "Typed Up for Windows $VERSION"
echo ""
echo "Typed Up for Windows $VERSION$( (( TEST )) && echo ' — a TRIAL release, signed with a throwaway key')"
ls -l "$OUT" | sed 's/^/    /'
(( TEST )) || echo "  Next: bash Scripts/publish.sh, then  git push origin windows-v$VERSION"
