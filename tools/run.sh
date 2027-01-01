#!/bin/sh
# tools/run.sh SECONDS  - timed dev run with thread dumps and frame captures.
# TAG=name keeps parallel runs apart: build/run$TAG.log, build/run$TAG.short, build/shots$TAG
export LC_ALL=C
cd "$(dirname "$0")/.." || exit 1
D=build/shots$TAG
: "${AVATAR_SAVES:=build/saves}"; export AVATAR_SAVES AVATAR_DEFAULTS=avatar.test # not the real memory cards
# AVATAR_SPEED=4 runs four times faster than real time. Input and frame times count console seconds.
# Runs hidden and muted; the sound goes to build/run$TAG.pcm (f32le, 48 kHz, stereo). SHOW=1 opens a normal window.
[ -z "$SHOW" ] && export AVATAR_HIDDEN=1 AVATAR_PCM=build/run$TAG.pcm
rm -rf "$D"; mkdir -p "$D"
AVATAR_MON=${MON:-4} AVATAR_SHOTS=$D PS2X_PERF_LOG=1 perl -e 'alarm shift; exec @ARGV' "$1" build/avatar_dev > build/run$TAG.log 2>&1 </dev/null
grep -v '^INFO\|^    >' build/run$TAG.log | cut -c1-${W:-170} | awk '!s[$0]++' > build/run$TAG.short
ls "$D" | wc -l | xargs echo "frames:"
