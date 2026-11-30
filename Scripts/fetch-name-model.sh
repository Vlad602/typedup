#!/usr/bin/env bash
#
# Gets the local language model for speaker names into .build/models (git-ignored), from a
# pinned revision of the official repository, checked by sha256:
#
#   Qwen3-4B, GGUF Q4_K_M (Qwen/Qwen3-4B-GGUF), Apache-2.0 — 2.5 GB.
#
# For developers only. The app downloads this model itself at its first launch, into
# ~/Library/Application Support/Typed Up/models/ (NameModelSetup; since 2026-11-10 it no longer
# ships inside the app). This script is for the dev CLIs (names-test --model, transcript-test
# --model) and to spare that download: build-app.sh puts this copy into the app's folder if the
# app has none yet. The pin (revision, size, sha256) is the same as in NameModelSetup.swift —
# change both together.
#
#   bash Scripts/fetch-name-model.sh              # download if missing (once; ~2.5 GB)
#   bash Scripts/fetch-name-model.sh --from FILE  # take an already downloaded copy (checked too)
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

REPO="Qwen/Qwen3-4B-GGUF"
REVISION="bc640142c66e1fdd12af0bd68f40445458f3869b"
FILE="Qwen3-4B-Q4_K_M.gguf"
SHA256="7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5"
SIZE=2497280256

DIR="$ROOT/.build/models"
MODEL="$DIR/$FILE"
OK="$MODEL.ok"   # "<size> <mtime> <sha256>" of the file that passed the check: no re-hash each build
mkdir -p "$DIR"

stamp() { echo "$(stat -f %z "$1") $(stat -f %m "$1") $SHA256"; }

if [[ -f "$MODEL" && -f "$OK" && "$(cat "$OK")" == "$(stamp "$MODEL")" ]]; then
    echo "==> name model: up to date ($FILE)"
else
    if [[ "${1:-}" == "--from" ]]; then
        echo "==> name model: copying ${2:?}"
        cp -c "$2" "$MODEL.part" 2>/dev/null || cp "$2" "$MODEL.part"
    elif [[ ! -f "$MODEL" ]]; then
        echo "==> name model: downloading $FILE (~2.5 GB, once)"
        curl -fL --retry 3 -C - -o "$MODEL.part" \
            "https://huggingface.co/$REPO/resolve/$REVISION/$FILE"
    else
        mv "$MODEL" "$MODEL.part"
    fi
    got_size="$(stat -f %z "$MODEL.part")"
    [[ "$got_size" == "$SIZE" ]] || { echo "error: $FILE is $got_size bytes, expected $SIZE" >&2; exit 1; }
    got="$(shasum -a 256 "$MODEL.part" | cut -d' ' -f1)"
    [[ "$got" == "$SHA256" ]] || { echo "error: $FILE sha256 $got, expected $SHA256" >&2; exit 1; }
    mv "$MODEL.part" "$MODEL"
    stamp "$MODEL" > "$OK"
    echo "    checked: $MODEL"
fi

LICENSE="$DIR/Qwen3-LICENSE.txt"
if [[ ! -s "$LICENSE" ]]; then
    curl -fsSL --retry 3 -o "$LICENSE" "https://huggingface.co/$REPO/resolve/$REVISION/LICENSE"
fi
