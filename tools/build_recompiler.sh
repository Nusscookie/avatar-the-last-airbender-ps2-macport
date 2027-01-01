#!/bin/sh
# Builds third_party/bin/ps2_recomp (only needed after changing the recompiler itself).
cd "$(dirname "$0")/.." || exit 1
R=$PWD/third_party; D=$R/deps
opts=""
for d in "$D"/*; do n=$(basename "$d" | tr a-z A-Z); opts="$opts -DFETCHCONTENT_SOURCE_DIR_$n=$d"; done
[ -f build/recompiler/build.ninja ] || [ -f build/recompiler/Makefile ] || cmake -S third_party/ps2recomp/ps2xRecomp -B build/recompiler -DCMAKE_BUILD_TYPE=Release "-DCMAKE_CXX_FLAGS=-DUSE_SSE2NEON -I$D/sse2neon" $opts > build/recompiler.cfg.log 2>&1 || { tail -15 build/recompiler.cfg.log; exit 1; }
cmake --build build/recompiler --target ps2_recomp -j 12 > build/recompiler.log 2>&1 || { grep -E "error" -A3 build/recompiler.log | head -30; exit 1; }
cp "$(find build/recompiler -name ps2_recomp -type f -perm +111 | head -1)" third_party/bin/ps2_recomp && echo "recompiler built"
