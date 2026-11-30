#!/usr/bin/env bash
#
# Puts the site and the update files on Cloudflare Pages — together, in one deployment:
#
#   bash Scripts/publish.sh
#
# A deployment replaces everything the project serves, so the two never go up apart: the site on
# its own would take the list of releases away from every installed copy. The site is built from
# Site/ (Scripts/build-site.py) as the draft — the final one waits for the seller's details in
# Site/site.json; the update files are dist/site/ as Scripts/release.sh left it, with the Windows
# app's in dist/site/windows/ (Scripts/release-windows.sh).
# The project is the one the app asks for its list (AppPaths.releaseList: https://<project>.pages.dev/),
# created with production branch main. Needs `npx wrangler login` once, in the account that owns it.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
die() { echo "error: $*" >&2; exit 1; }

PROJECT="$(sed -n 's|.*releaseList = URL(string: "https://\([a-z0-9-]*\)\.pages\.dev/releases\.txt").*|\1|p' \
    Sources/RecorderLogic/AppPaths.swift)"
[[ -n "$PROJECT" ]] || die "AppPaths.releaseList is not a Cloudflare Pages address — publish by hand"
LIST="dist/site/releases.txt"
LIVE="https://$PROJECT.pages.dev/releases.txt"
[[ -f "$LIST" ]] || die "no release to publish: bash Scripts/release.sh … first"
# The site goes up as it is in main, like the releases: not from a branch half-way through.
[[ "$(git rev-parse --abbrev-ref HEAD)" == "main" && -z "$(git status --porcelain)" ]] || die "publish from a clean main"

# What goes up must be whole and not older than what is up: every file the list names is here, and
# the newest build is at least the one served now (a folder from another Mac would roll it back).
SERVED="$(mktemp)"
STAGE="$(mktemp -d)"
trap 'rm -rf "${STAGE:?}" "${SERVED:?}"' EXIT
# Nothing served yet is a 404; anything else that is not the list stops here, not the check.
CODE="$(curl -s -o "$SERVED" -w '%{http_code}' "$LIVE" || true)"
case "$CODE" in
    200) ;;
    404) : > "$SERVED" ;;
    *) die "can't read $LIVE (it answers ${CODE:-nothing}): can't see what is served now" ;;
esac
python3 - "$LIST" "$SERVED" <<'EOF' || exit 1
import json, pathlib, sys
def releases(path):
    text = pathlib.Path(path).read_text()
    return json.loads(text.split("\n", 1)[1])["releases"] if text else []
here, served = releases(sys.argv[1]), releases(sys.argv[2])
missing = [r["file"] for r in here if not (pathlib.Path(sys.argv[1]).parent / r["file"]).is_file()]
if missing:
    sys.exit("error: the list names files that are not in dist/site: " + ", ".join(missing))
newest = lambda rs: max((r["build"] for r in rs), default=0)
if newest(served) > newest(here):
    sys.exit(f"error: build {newest(served)} is served now, dist/site has only {newest(here)} — nothing older goes up")
EOF

# The same for Windows: a deployment without dist/site/windows/ would take the updates away from
# every installed Windows copy, one with an older version would roll them back.
WIN_LIST="dist/site/windows/latest.json"
WIN_LIVE="https://$PROJECT.pages.dev/windows/latest.json"
CODE="$(curl -s -o "$SERVED" -w '%{http_code}' "$WIN_LIVE" || true)"
case "$CODE" in
    200) ;;
    404) : > "$SERVED" ;;
    *) die "can't read $WIN_LIVE (it answers ${CODE:-nothing}): can't see what is served now" ;;
esac
python3 - "$WIN_LIST" "$SERVED" <<'EOF' || exit 1
import json, pathlib, sys
here, served = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]).read_text()
if not here.is_file():
    if served:
        sys.exit(f"error: Windows updates are served now and {here} is not here — release-windows.sh first")
    sys.exit(0)
latest = json.loads(here.read_text())
missing = [p["url"] for p in latest["platforms"].values() if not (here.parent / p["url"].rsplit("/", 1)[1]).is_file()]
if missing:
    sys.exit("error: windows/latest.json names files that are not in dist/site/windows: " + ", ".join(missing))
v = lambda s: tuple(int(p) for p in s.lstrip("v").split("."))
if served and v(json.loads(served)["version"]) > v(latest["version"]):
    sys.exit(f"error: Windows {json.loads(served)['version']} is served now, dist/site has only {latest['version']}")
EOF

python3 Scripts/build-site.py --out "$STAGE" >/dev/null
cp -R dist/site/. "$STAGE/"
npx --yes wrangler@4.168.0 pages deploy "$STAGE" --project-name "$PROJECT" --branch main --commit-dirty=true

# Up only when the address the copies ask serves this very list (a deployment to a branch that is
# not production would not change it).
for _ in 1 2 3 4 5; do
    if curl -sf "$LIVE" | cmp -s - "$LIST" && { [[ ! -f "$WIN_LIST" ]] || curl -sf "$WIN_LIVE" | cmp -s - "$WIN_LIST"; }; then
        echo "published: https://$PROJECT.pages.dev/  (lists: $LIVE$([[ -f "$WIN_LIST" ]] && echo ", $WIN_LIVE"))"
        exit 0
    fi
    sleep 3
done
die "$LIVE (or $WIN_LIVE) does not serve what dist/site has after the deployment — is main the project's production branch?"
