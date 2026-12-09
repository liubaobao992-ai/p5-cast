#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="${1:?CMake build directory required}"
info="${2:?configured Info.plist required}"
sign="${3:--}"
app="$out/Veyra.app"
resources="$app/Contents/Resources"
scratch="$out/swift"
export MACOSX_DEPLOYMENT_TARGET=26.0
swift build -c release --product Veyra --scratch-path "$scratch" -j 2
bin="$(swift build -c release --scratch-path "$scratch" --show-bin-path)"
mkdir -p "$app/Contents/MacOS" "$resources"
install -m 755 "$bin/Veyra" "$app/Contents/MacOS/Veyra"
install -m 644 "$info" "$app/Contents/Info.plist"
cp App/Enhance.metal App/Valley.metal ../LICENSE ../NOTICE.md "$resources/"
cp ../qml/Veyra/logo.png "$resources/VeyraMark.png"
icons="$out/Veyra.iconset"
mkdir -p "$icons"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" ../assets/veyra-app-icon.png --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size*2))" "$((size*2))" ../assets/veyra-app-icon.png --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil --convert icns "$icons" --output "$resources/Veyra.icns"
plutil -lint "$app/Contents/Info.plist"
codesign --force --timestamp=none --sign "$sign" "$app"
codesign --verify --deep --strict "$app"
printf 'Built %s\n' "$app"
