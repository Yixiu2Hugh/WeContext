#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# This local app never embeds the update framework.
export WECONTEXT_ENABLE_SPARKLE=0
name=WeContext
mkdir -p build
scratch=$(mktemp -d "$PWD/build/local.XXXXXXXX")
app="$scratch/$name.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$scratch/AppIcon.iconset"
swift build -c release --product AIConversationSync
bin=$(swift build -c release --show-bin-path)
cp "$bin/AIConversationSync" "$app/Contents/MacOS/$name"
swift Scripts/AppIcon.swift Resources/icon.png "$scratch/AppIcon.iconset"
iconutil -c icns "$scratch/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp LICENSE ImporterKit/Sources/CZstd/LICENSE.zstd Resources/LICENSE.Sparkle "$app/Contents/Resources/"
cp Resources/icon-*.png "$app/Contents/Resources/"
cp Resources/Info.plist "$app/Contents/"
plutil -lint "$app/Contents/Info.plist"
printf "%s\n" "$app"
