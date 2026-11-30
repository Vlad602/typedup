#!/usr/bin/env bash
#
# Builds the WebRTC audio-processing library (echo cancellation + noise suppression) that
# the app links statically, from a pinned, checksummed source:
#
#   webrtc-audio-processing (PulseAudio's standalone copy of WebRTC's APM), BSD-3-Clause
#   abseil-cpp (its dependency, built in as a meson subproject), Apache-2.0
#
# Output: Vendor/webrtc/{include, lib/libwebrtc_apm.a, LICENSES, STAMP} (git-ignored).
# build-app.sh runs this when the library is missing or the pin below changed; the first run
# downloads ~5 MB of source and takes a few minutes, later runs return at once.
# Needs: git, curl, python3 (for a private meson/ninja), Command Line Tools.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

WEBRTC_REPO="https://gitlab.freedesktop.org/pulseaudio/webrtc-audio-processing.git"
WEBRTC_TAG="v2.1"
WEBRTC_COMMIT="846fe90a289f58b7c9303a635142aa2c7caa93e5"
MESON_VERSION="1.12.1"
NINJA_VERSION="1.13.2"
# Bump the last part when the build recipe changes, so existing checkouts rebuild.
STAMP="$WEBRTC_TAG-$WEBRTC_COMMIT-2"

OUT="$ROOT/Vendor/webrtc"
WORK="$ROOT/.build/webrtc"

if [[ -f "$OUT/STAMP" && "$(cat "$OUT/STAMP")" == "$STAMP" && -f "$OUT/lib/libwebrtc_apm.a" ]]; then
    echo "==> webrtc audio processing: up to date ($WEBRTC_TAG)"
    exit 0
fi
echo "==> building webrtc audio processing $WEBRTC_TAG (one-time, a few minutes)"

for tool in git curl python3 shasum libtool; do
    command -v "$tool" >/dev/null || { echo "error: $tool not found" >&2; exit 1; }
done

mkdir -p "$WORK"

# meson + ninja in a private venv: nothing installed system-wide.
if [[ ! -x "$WORK/venv/bin/meson" || "$("$WORK/venv/bin/meson" --version)" != "$MESON_VERSION" ]]; then
    python3 -m venv "$WORK/venv"
    "$WORK/venv/bin/pip" install -q --disable-pip-version-check "meson==$MESON_VERSION" "ninja==$NINJA_VERSION"
fi
export PATH="$WORK/venv/bin:$PATH"

SRC="$WORK/src"
rm -rf "${SRC:?}"
git -c advice.detachedHead=false clone -q --depth 1 --branch "$WEBRTC_TAG" "$WEBRTC_REPO" "$SRC"
HEAD_COMMIT="$(git -C "$SRC" rev-parse HEAD)"
if [[ "$HEAD_COMMIT" != "$WEBRTC_COMMIT" ]]; then
    echo "error: $WEBRTC_TAG is $HEAD_COMMIT, expected $WEBRTC_COMMIT — the tag moved" >&2
    exit 1
fi

# abseil comes as a meson wrap. Fetch its files ourselves (meson's own downloader fails on
# Pythons without system certificates) and check them against the hashes in the wrap file.
WRAP="$SRC/subprojects/abseil-cpp.wrap"
wrap_value() { sed -n "s/^$1 *= *//p" "$WRAP" | head -1; }
CACHE="$SRC/subprojects/packagecache"
mkdir -p "$CACHE"
for kind in source patch; do
    url="$(wrap_value "${kind}_url")"
    file="$(wrap_value "${kind}_filename")"
    hash="$(wrap_value "${kind}_hash")"
    [[ -n "$url" && -n "$file" && -n "$hash" ]] || { echo "error: no $kind in $WRAP" >&2; exit 1; }
    curl -sSfL --retry 3 --max-time 300 -o "$CACHE/$file" "$url"
    got="$(shasum -a 256 "$CACHE/$file" | cut -d' ' -f1)"
    if [[ "$got" != "$hash" ]]; then
        echo "error: $file sha256 $got, expected $hash" >&2
        exit 1
    fi
done

# The app targets macOS 15; without this the objects would say "built for macOS <host>".
export MACOSX_DEPLOYMENT_TARGET=15.0
BUILD="$SRC/build"
meson setup "$BUILD" "$SRC" --prefix="$WORK/install" --buildtype=release \
    -Ddefault_library=static --force-fallback-for=abseil-cpp > "$WORK/setup.log" 2>&1 \
    || { tail -20 "$WORK/setup.log" >&2; exit 1; }
ninja -C "$BUILD" > "$WORK/build.log" 2>&1 || { grep -E "error" "$WORK/build.log" | head -20 >&2; exit 1; }
rm -rf "${WORK:?}/install"
meson install -C "$BUILD" > "$WORK/install.log" 2>&1 || { tail -20 "$WORK/install.log" >&2; exit 1; }

ABSL_SRC="$(ls -d "$SRC"/subprojects/abseil-cpp-*/ | head -1)"
ABSL_LIBS=("$BUILD"/subprojects/abseil-cpp-*/libabsl_*.a)
[[ -f "${ABSL_LIBS[0]}" ]] || { echo "error: abseil libraries not built" >&2; exit 1; }

TMP="$OUT.tmp"
rm -rf "${TMP:?}"
mkdir -p "$TMP/lib" "$TMP/include" "$TMP/LICENSES"
# One archive: the app links a single -lwebrtc_apm.
libtool -static -no_warning_for_no_symbols -o "$TMP/lib/libwebrtc_apm.a" \
    "$WORK/install/lib/libwebrtc-audio-processing-2.a" "${ABSL_LIBS[@]}"
cp -R "$WORK/install/include/webrtc-audio-processing-2/." "$TMP/include/"
# The WebRTC headers include abseil headers; copy those (headers only).
(cd "$ABSL_SRC" && find absl \( -name '*.h' -o -name '*.inc' \) -print0 | xargs -0 tar -cf -) | tar -xf - -C "$TMP/include"
# One text for the app's Acknowledgements: the package's own license, then every license file in
# the WebRTC tree — its patent grant and the code it carries inside (rnnoise, pffft, Ooura FFT, …),
# each under the path it came from. Found, not listed: a new pin brings its own set.
{
    cat "$SRC/COPYING"
    (cd "$SRC" && find webrtc -type f \( -name 'LICENSE*' -o -name 'COPYING*' -o -name 'PATENTS*' \) | sort) \
        | while IFS= read -r file; do
            printf '\n\n%s\n%s\n\n' "--------------------------------------------------------------------------------" "$file"
            cat "$SRC/$file"
        done
} > "$TMP/LICENSES/WebRTC audio processing.txt"
grep -q "Xiph.Org Foundation" "$TMP/LICENSES/WebRTC audio processing.txt" \
    || { echo "error: the licenses of the code inside WebRTC were not found in $SRC/webrtc" >&2; exit 1; }
cp "$ABSL_SRC/LICENSE" "$TMP/LICENSES/abseil-cpp.txt"
echo "$STAMP" > "$TMP/STAMP"

rm -rf "${OUT:?}"
mv "$TMP" "$OUT"
echo "    built: $OUT/lib/libwebrtc_apm.a ($(du -h "$OUT/lib/libwebrtc_apm.a" | cut -f1))"
