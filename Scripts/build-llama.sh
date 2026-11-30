#!/usr/bin/env bash
#
# Builds llama.cpp — the engine that runs the local language model for speaker names — as one
# static library that the app links, from a pinned source:
#
#   llama.cpp (ggml-org), MIT. Metal backend with its shaders embedded, CPU fallback through
#   Accelerate; no network code (LLAMA_CURL off), no server, no tools.
#
# Output: Vendor/llama/{include, lib/libllama_all.a, LICENSES, STAMP} (git-ignored).
# build-app.sh runs this when the library is missing or the pin below changed; the first run
# downloads ~30 MB of source and takes a few minutes, later runs return at once.
# Needs: git, python3 (for a private cmake), Command Line Tools.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

LLAMA_REPO="https://github.com/ggml-org/llama.cpp.git"
LLAMA_TAG="b12110"
LLAMA_COMMIT="cd959bae99ff4bed22bef2604f45241c09bbb8c8"
CMAKE_VERSION="4.4.4"
# Bump the last part when the build recipe changes, so existing checkouts rebuild.
STAMP="$LLAMA_TAG-$LLAMA_COMMIT-2"

OUT="$ROOT/Vendor/llama"
WORK="$ROOT/.build/llama"

if [[ -f "$OUT/STAMP" && "$(cat "$OUT/STAMP")" == "$STAMP" && -f "$OUT/lib/libllama_all.a" ]]; then
    echo "==> llama.cpp: up to date ($LLAMA_TAG)"
    exit 0
fi
echo "==> building llama.cpp $LLAMA_TAG (one-time, a few minutes)"

for tool in git python3 libtool; do
    command -v "$tool" >/dev/null || { echo "error: $tool not found" >&2; exit 1; }
done

mkdir -p "$WORK"

# cmake in a private venv: nothing installed system-wide.
if [[ ! -x "$WORK/venv/bin/cmake" || "$("$WORK/venv/bin/cmake" --version | head -1)" != "cmake version $CMAKE_VERSION" ]]; then
    python3 -m venv "$WORK/venv"
    "$WORK/venv/bin/pip" install -q --disable-pip-version-check "cmake==$CMAKE_VERSION"
fi
CMAKE="$WORK/venv/bin/cmake"

SRC="$WORK/src"
rm -rf "${SRC:?}"
git -c advice.detachedHead=false clone -q --depth 1 --branch "$LLAMA_TAG" "$LLAMA_REPO" "$SRC"
HEAD_COMMIT="$(git -C "$SRC" rev-parse HEAD)"
if [[ "$HEAD_COMMIT" != "$LLAMA_COMMIT" ]]; then
    echo "error: $LLAMA_TAG is $HEAD_COMMIT, expected $LLAMA_COMMIT — the tag moved" >&2
    exit 1
fi

BUILD="$WORK/build"
rm -rf "${BUILD:?}"
# GGML_NATIVE off: the library must run on any Apple Silicon Mac, not only this one.
"$CMAKE" -S "$SRC" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON \
    -DGGML_BLAS=ON -DGGML_ACCELERATE=ON -DLLAMA_CURL=OFF -DLLAMA_OPENSSL=OFF \
    -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_TOOLS=OFF \
    -DLLAMA_BUILD_SERVER=OFF -DLLAMA_BUILD_COMMON=OFF > "$WORK/configure.log" 2>&1 \
    || { tail -20 "$WORK/configure.log" >&2; exit 1; }
"$CMAKE" --build "$BUILD" --target llama -j "$(sysctl -n hw.ncpu)" > "$WORK/build.log" 2>&1 \
    || { grep -E "error" "$WORK/build.log" | head -20 >&2; exit 1; }

LIBS=("$BUILD/src/libllama.a" "$BUILD"/ggml/src/libggml*.a "$BUILD"/ggml/src/ggml-*/libggml-*.a)
for lib in "${LIBS[@]}"; do [[ -f "$lib" ]] || { echo "error: $lib not built" >&2; exit 1; }; done

TMP="$OUT.tmp"
rm -rf "${TMP:?}"
mkdir -p "$TMP/lib" "$TMP/include" "$TMP/LICENSES"
# One archive: the app links a single -lllama_all.
libtool -static -no_warning_for_no_symbols -o "$TMP/lib/libllama_all.a" "${LIBS[@]}"
cp "$SRC/include/llama.h" "$TMP/include/"
cp "$SRC"/ggml/include/*.h "$TMP/include/"
# The license for the app's Acknowledgements. llama.cpp's own (MIT) covers almost all of it; two
# pieces in what we build are by other authors, under the same MIT terms, and their copyright
# lines have to travel with the binary. They are comments in the source, not files, so they are
# written out here — and checked: a new pin with another author's code in it stops the build until
# this list is brought up to date.
OTHER_AUTHORS="$(cd "$SRC" && grep -rIhoi --exclude-dir=kleidiai 'copyright.*' \
        src ggml/src/*.c ggml/src/*.cpp ggml/src/*.h ggml/src/ggml-cpu ggml/src/ggml-metal ggml/src/ggml-blas \
    | grep -v -i -e 'copyright notice' -e 'copyright holders' | LC_ALL=C sort -u)"
EXPECTED_AUTHORS="Copyright (c) 2023 Jeffrey Quesnelle and Bowen Peng.
Copyright 2024 Mozilla Foundation"
if [[ "$OTHER_AUTHORS" != "$EXPECTED_AUTHORS" ]]; then
    echo "error: the copyright lines in the llama.cpp sources we build are not the two known ones:" >&2
    echo "$OTHER_AUTHORS" >&2
    echo "Bring the list in $0 (and the text it writes) up to date." >&2
    exit 1
fi
{
    cat "$SRC/LICENSE"
    cat <<'EOF'

--------------------------------------------------------------------------------
Parts of llama.cpp by other authors, under the same MIT terms as above:

tinyBLAS (ggml/src/ggml-cpu/llamafile/sgemm.cpp)
    Copyright 2024 Mozilla Foundation

YaRN RoPE (ggml/src/ggml-cpu/ops.cpp, ggml/src/ggml-metal/kernels/rope.metal)
    Copyright (c) 2023 Jeffrey Quesnelle and Bowen Peng
EOF
} > "$TMP/LICENSES/llama.cpp.txt"
echo "$STAMP" > "$TMP/STAMP"

rm -rf "${OUT:?}"
mv "$TMP" "$OUT"
echo "    built: $OUT/lib/libllama_all.a ($(du -h "$OUT/lib/libllama_all.a" | cut -f1))"
