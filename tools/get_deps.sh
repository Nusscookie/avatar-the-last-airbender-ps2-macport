#!/bin/sh
# Downloads the pinned third-party sources into third_party/ and applies this project's changes (patches/).
set -e
cd "$(dirname "$0")/.."
get() { # folder repository commit [patch]
  [ -f "$1/.ready" ] && return
  if [ -e "$1" ]; then echo "$1 exists already: left as it is"; return; fi
  echo "downloading $2"
  rm -rf "$1.part"; mkdir -p "$1.part"
  git -C "$1.part" init -q
  git -C "$1.part" fetch -q --depth 1 "https://github.com/$2.git" "$3"
  git -C "$1.part" -c advice.detachedHead=false checkout -q FETCH_HEAD
  [ -z "$4" ] || git -C "$1.part" apply "$PWD/patches/$4"
  touch "$1.part/.ready"
  mv "$1.part" "$1"
}
get third_party/ps2recomp ran-j/PS2Recomp d21b8ac6cdb50e76e9f5417619cc07d5b4b4dac9 ps2recomp.patch
get third_party/deps/raylib raysan5/raylib c1ab645ca298a2801097931d1079b10ff7eb9df8 raylib.patch # 5.5
get third_party/deps/sse2neon DLTcollab/sse2neon 92f6de174717aef09033ad21568d5bb9e5470404 # 1.9.1
get third_party/deps/elfio serge1/ELFIO 8ae6cec5d60495822ecd57d736f66149da9b1830 # 3.12
get third_party/deps/toml11 ToruNiina/toml11 be08ba2be2a964edcdb3d3e3ea8d100abc26f286 # 4.4.0
get third_party/deps/fmt fmtlib/fmt 407c905e45ad75fc29bf0f9bb7c5c2fd3475976f # 12.1.0
get third_party/deps/libdwarf davea42/libdwarf-code 2e088b983562860f497b4fd789a3e61524eb857c # 2.2.0
get third_party/deps/rabbitizer Decompollaborate/rabbitizer d5804fa488474830a47fbf9f3693048ec1e45589 # 1.14.3
