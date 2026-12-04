#!/bin/sh
set -eu
dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
mkdir -p "$dir/Resources"
tmp="$(mktemp "$dir/Resources/.scrcpy-server.XXXXXX")"
trap 'rm -f "$tmp"' EXIT HUP INT TERM
curl -fL --retry 3 "https://github.com/Genymobile/scrcpy/releases/download/v3.3.4/scrcpy-server-v3.3.4" -o "$tmp"
echo "8588238c9a5a00aa542906b6ec7e6d5541d9ffb9b5d0f6e1bc0e365e2303079e  $tmp" | shasum -a 256 -c
mv "$tmp" "$dir/Resources/scrcpy-server.jar"
