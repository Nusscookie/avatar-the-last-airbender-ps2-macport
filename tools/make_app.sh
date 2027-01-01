#!/bin/sh
# Builds "Avatar The Legend of Aang.app" in the project folder, complete with game data.
# The app contains the copyrighted game: it is for the owner of the disc only. Never publish it.
set -e
cd "$(dirname "$0")/.."
mkdir -p build
NAME="Avatar The Legend of Aang.app"
APP="build/$NAME" # put together here and then swapped in, so a game that is still open keeps its files
cmake -S . -B build > build/make_app.log 2>&1 && cmake --build build -j 10 >> build/make_app.log 2>&1 || { tail -30 build/make_app.log; exit 1; }
# The icon is drawn from the game's own artwork on the disc, so it is not in the repository either.
swiftc -O app/icon.swift -o build/mkicon
swiftc -O app/seticon.swift -o build/seticon
rm -rf build/AppIcon.iconset; mkdir -p build/AppIcon.iconset
for s in 16 32 128 256 512; do
  build/mkicon gamedata/STATIC.RAW build/AppIcon.iconset/icon_${s}x$s.png $s
  build/mkicon gamedata/STATIC.RAW build/AppIcon.iconset/icon_${s}x$s@2x.png $((s * 2))
done
iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/gamedata"
cp build/avatar_dev "$APP/Contents/MacOS/Avatar"
strip -x "$APP/Contents/MacOS/Avatar" 2>/dev/null
minos=$(otool -l build/avatar_dev | awk '/minos/ { print $2; exit }')
sed "s/@MINOS@/$minos/" app/Info.plist > "$APP/Contents/Info.plist"
cp build/AppIcon.icns "$APP/Contents/Resources/"
# cp -c shares the disk space with the originals (APFS clone).
for f in gamedata/*; do
  case "$f" in */mc0|*/mc1) ;; *) cp -cR "$f" "$APP/Contents/Resources/gamedata/" ;; esac
done
codesign --force -s - "$APP"
codesign --verify "$APP"
build/seticon build/AppIcon.icns "$APP"
rm -rf "$NAME"; mv "$APP" "$NAME"
echo "built: $PWD/$NAME"
