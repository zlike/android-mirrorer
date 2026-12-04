#!/bin/sh
set -eu

root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
swift build --package-path "$root" --product AndroidMirrorerApp
bin_dir="$(swift build --package-path "$root" --show-bin-path)"
app="$root/.build/Android Mirrorer.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS"
cp "$bin_dir/AndroidMirrorerApp" "$contents/MacOS/AndroidMirrorerApp"
cp "$root/Resources/Info.plist" "$contents/Info.plist"
plutil -replace CFBundleExecutable -string AndroidMirrorerApp "$contents/Info.plist"
plutil -replace CFBundleIdentifier -string dev.zlike.android-mirrorer "$contents/Info.plist"
plutil -replace CFBundleName -string "Android Mirrorer" "$contents/Info.plist"
codesign --force --sign - "$app"
printf 'Built %s\n' "$app"
