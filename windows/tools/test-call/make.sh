#!/usr/bin/env bash
#
# A made-up call in Typed Up's recording format — three AAC tracks, 48 kHz mono: 1 the mix, 2 the
# room (microphone), 3 the call — for the transcription check (.github/workflows/windows.yml). The room
# says two lines in Russian at 2 s and 13 s, over a faint room noise; the call answers in English at
# 6 s and 18 s, over digital silence. macOS voices, no real call. On a Mac, with ffmpeg:
#
#   bash windows/tools/test-call/make.sh        # → windows/tools/test-call/test-call.m4a
#
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
say -v Milena -o "$work/r1.aiff" "Привет! Ты меня хорошо слышишь?"
say -v Daniel -o "$work/c1.aiff" "Yes, I can hear you clearly. Shall we go through the plan for Tuesday?"
say -v Milena -o "$work/r2.aiff" "Да, давай начнём с бюджета на следующий квартал."
say -v Daniel -o "$work/c2.aiff" "Sounds good. I will send the numbers right after the call."
ffmpeg -y -loglevel error -i "$work/r1.aiff" -i "$work/r2.aiff" -i "$work/c1.aiff" -i "$work/c2.aiff" -filter_complex "\
[0]aresample=48000,adelay=2000[r1];[1]aresample=48000,adelay=13000[r2];\
[2]aresample=48000,adelay=6000[c1];[3]aresample=48000,adelay=18000[c2];\
anoisesrc=d=30:c=pink:r=48000:a=0.0006:seed=7[n];\
[r1][r2][n]amix=inputs=3:normalize=0:duration=longest,atrim=0:30,asplit=2[room][room2];\
[c1][c2]amix=inputs=2:normalize=0,apad=whole_dur=30,atrim=0:30,asplit=2[call][call2];\
[room2][call2]amix=inputs=2:normalize=0[mix]" \
    -map '[mix]' -map '[room]' -map '[call]' -c:a aac -b:a 96k -ac 1 -ar 48000 "$here/test-call.m4a"
echo "$here/test-call.m4a"
# A file of the person's own, as "Transcribe a file…" makes it: one track, seven seconds of the call's
# first line ("… the plan for Tuesday?"). The transcription check reads it as one side, "Speaker 1".
ffmpeg -y -loglevel error -i "$here/test-call.m4a" -map 0:a:2 -ss 5 -t 7 -c:a aac -b:a 96k -ac 1 -ar 48000 "$here/one-track.m4a"
echo "$here/one-track.m4a"
