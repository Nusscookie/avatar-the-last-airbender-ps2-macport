#!/bin/sh
# build + timed run + filtered log:  tools/br.sh SECONDS [LINES]
export LC_ALL=C
cd "$(dirname "$0")/.." || exit 1
cmake --build build --target avatar_dev -j 14 2>&1 | grep -E 'error:|FAILED|Undefined|referenced' | head -20
tools/run.sh "$1" 2>/dev/null
grep -v 'loaded IRX\|SIF module\|^FMOD :\|^$\|segment\|code region\|IOP printf\|IOP Kprintf' build/run.short | head -"${2:-50}"
