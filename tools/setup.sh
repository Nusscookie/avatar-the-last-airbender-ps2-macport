#!/bin/sh
# Builds the Mac app from your own disc:  tools/setup.sh DISC
# DISC is the mounted disc (for example /Volumes/AVATAR06) or an .iso image of it.
set -e
cd "$(dirname "$0")/.."
fail() { echo "$*" >&2; exit 1; }
[ "$(uname -m)" = arm64 ] || fail "This port needs a Mac with Apple silicon."
for t in cmake python3 git swiftc; do command -v $t > /dev/null || fail "$t is missing. Install Xcode (or its command line tools), and cmake from https://cmake.org or Homebrew."; done

if [ ! -f gamedata/SLES_541.88 ]; then
  [ -n "$1" ] || fail "usage: tools/setup.sh /Volumes/YOUR_DISC   or   tools/setup.sh game.iso"
  disc=$1; mounted=
  if [ -f "$disc" ]; then
    mounted=$(mktemp -d)
    hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mounted" "$disc" || fail "cannot open $disc"
    trap 'hdiutil detach -quiet "$mounted"' EXIT
    disc=$mounted
  fi
  [ -f "$disc/SLES_541.88" ] || fail "$disc is not the European disc SLES-54188. Other versions of the game have different code and do not work."
  echo "copying the disc"
  rm -rf gamedata.part; cp -R "$disc" gamedata.part; chmod -R u+w gamedata.part
  mkdir -p gamedata; mv gamedata.part/* gamedata/; rm -rf gamedata.part
fi
[ "$(shasum -a 256 gamedata/SLES_541.88 | cut -d' ' -f1)" = 6d107e6f4dec065e4e36a6a19802ff6f998a5df01c04cbcac019d13d8bf76598 ] ||
  fail "gamedata/SLES_541.88 is not the expected file. The disc may be unreadable or a different release."

mkdir -p build third_party/bin
tools/get_deps.sh
[ -x third_party/bin/ps2_recomp ] || { echo "building the translator"; tools/build_recompiler.sh; }
[ -f generated/register_functions.cpp ] || { echo "translating the game to C++"; tools/gen.sh; }
[ -f generated_vu/vu_programs.cpp ] || { echo "translating the vector unit programs"; python3 tools/vuscan.py gamedata > build/vuscan.log; mkdir -p generated_vu; python3 tools/vugen.py > build/vugen.log; }
echo "building the app"
tools/make_app.sh
# The same copy the app makes at its first start, so that it can be played at once.
[ -f "$HOME/Library/Application Support/Avatar The Legend of Aang/Game Files/SLES_541.88" ] ||
  AVATAR_INSTALL=gamedata "Avatar The Legend of Aang.app/Contents/MacOS/Avatar"
