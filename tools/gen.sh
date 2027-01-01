#!/bin/sh
# Regenerate the native C++ from the disc executable (incremental: only changed files are replaced).
cd "$(dirname "$0")/.." || exit 1
rm -rf build/gen_new; mkdir -p build/gen_new generated
sed 's#^output = .*#output = "build/gen_new"#' config/avatar.toml > build/gen.toml
third_party/bin/ps2_recomp build/gen.toml > build/recomp.log 2>&1 </dev/null || { tail -5 build/recomp.log; exit 1; }
rsync -rc --delete build/gen_new/ generated/ ; rm -rf build/gen_new
