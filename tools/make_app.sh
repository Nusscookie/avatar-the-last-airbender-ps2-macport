#!/bin/sh
# tools/make_app.sh           builds "Avatar The Legend of Aang.app" in the project folder, with the game's own icon
# tools/make_app.sh release   builds the app to pass on, and a .zip of it, in build/release: nothing in it is a file from
#                             the disc, and its icon is a neutral one
# Neither holds the game files: the app copies them from the disc at its first start. But both hold the game's program,
# translated. That is still the publisher's work; see "Passing the app on" in README.md.
set -e
cd "$(dirname "$0")/.."
mkdir -p build
NAME="Avatar The Legend of Aang.app"
APP="build/$NAME" # put together here and then swapped in, so a game that is still open keeps its files
art=gamedata/STATIC.RAW
[ "$1" != release ] && [ -f $art ] || art=
cmake -S . -B build > build/make_app.log 2>&1 && cmake --build build -j 10 --target avatar_dev >> build/make_app.log 2>&1 || { tail -30 build/make_app.log; exit 1; }
swiftc -O app/IconArt.swift app/mkicon/main.swift -o build/mkicon
rm -rf build/AppIcon.iconset; mkdir -p build/AppIcon.iconset
for s in 16 32 128 256 512; do
  build/mkicon build/AppIcon.iconset/icon_${s}x$s.png $s $art
  build/mkicon build/AppIcon.iconset/icon_${s}x$s@2x.png $((s * 2)) $art
done
iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/avatar_dev "$APP/Contents/MacOS/Avatar"
strip -x "$APP/Contents/MacOS/Avatar" 2>/dev/null
minos=$(otool -l build/avatar_dev | awk '/minos/ { print $2; exit }')
sed "s/@MINOS@/$minos/" app/Info.plist > "$APP/Contents/Info.plist"
cp build/AppIcon.icns LICENSE "$APP/Contents/Resources/"
codesign --force -s - "$APP"

if [ "$1" = release ]; then
  codesign --verify --strict "$APP"
  found=$(cd "$APP" && find . -type f | sort | tr '\n' ' ')
  [ "$found" = "./Contents/Info.plist ./Contents/MacOS/Avatar ./Contents/Resources/AppIcon.icns ./Contents/Resources/LICENSE ./Contents/_CodeSignature/CodeResources " ] || { echo "unexpected files in the app: $found" >&2; exit 1; }
  if strings -a "$APP/Contents/MacOS/Avatar" | grep -F -e "$HOME" -e "$PWD"; then echo "the app contains paths of this Mac" >&2; exit 1; fi
  rm -rf build/release; mkdir -p build/release; mv "$APP" build/release/
  (cd build/release && ditto -c -k --norsrc --keepParent "$NAME" Avatar-Mac.zip)
  echo "built: $PWD/build/release/$NAME and Avatar-Mac.zip"
  exit
fi
codesign --verify "$APP"
swiftc -O app/seticon.swift -o build/seticon
build/seticon build/AppIcon.icns "$APP"
rm -rf "$NAME"; mv "$APP" "$NAME"
echo "built: $PWD/$NAME"
