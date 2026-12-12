#!/bin/bash
# Builds dist/LogiBar.app: a universal binary (Apple silicon and Intel),
# ad-hoc signed. Needs only the Xcode command line tools, no network.
set -euo pipefail
cd "$(dirname "$0")"

work="$PWD/.build/packaging"
app="$work/LogiBar.app"
cache="$PWD/.build/ModuleCache"
mkdir -p "$work" "$cache" dist
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

for arch in arm64 x86_64; do
    xcrun swiftc -O -whole-module-optimization -module-cache-path "$cache" \
        -target "$arch-apple-macosx14.0" -module-name LogiBar \
        Sources/LogiBar/*.swift -o "$work/LogiBar-$arch"
done
lipo -create "$work/LogiBar-arm64" "$work/LogiBar-x86_64" -output "$app/Contents/MacOS/LogiBar"

xcrun swiftc -module-cache-path "$cache" Scripts/Icon.swift \
    Sources/LogiBar/Icons.swift Sources/LogiBar/Protocol.swift -o "$work/icon"
"$work/icon" "$app/Contents/Resources/LogiBar.icns"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp -R Resources/*.lproj "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist" >/dev/null

codesign --force --sign - "$app"
codesign --verify --strict "$app"
rm -rf dist/LogiBar.app
mv "$app" dist/
echo "Built $PWD/dist/LogiBar.app ($(lipo -archs dist/LogiBar.app/Contents/MacOS/LogiBar))"
