#!/bin/sh
set -eu

root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
server="$root/ScrcpyCore/Resources/scrcpy-server.jar"
if [ ! -f "$server" ]; then
    echo "Missing scrcpy server; run: sh ScrcpyCore/fetch-server.sh" >&2
    exit 1
fi
echo "8588238c9a5a00aa542906b6ec7e6d5541d9ffb9b5d0f6e1bc0e365e2303079e  $server" | shasum -a 256 -c
swift build --package-path "$root" --product AndroidMirrorerApp
bin_dir="$(swift build --package-path "$root" --show-bin-path)"
app="$root/.build/Android Mirrorer.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp "$bin_dir/AndroidMirrorerApp" "$contents/MacOS/AndroidMirrorerApp"
cp "$server" "$contents/Resources/scrcpy-server.jar"
ditto "$bin_dir/MediaPipeline_MediaPipeline.bundle" "$contents/Resources/MediaPipeline_MediaPipeline.bundle"
cp "$root/Resources/Info.plist" "$contents/Info.plist"
plutil -replace CFBundleExecutable -string AndroidMirrorerApp "$contents/Info.plist"
plutil -replace CFBundleIdentifier -string dev.zlike.android-mirrorer "$contents/Info.plist"
plutil -replace CFBundleName -string "Android Mirrorer" "$contents/Info.plist"
codesign --force --sign - "$app"
printf 'Built %s\n' "$app"
