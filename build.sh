#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
python3 verify.py
checkdir=$(mktemp -d)
trap 'rm -rf "$checkdir"' EXIT
swiftc -swift-version 5 App/RadarCore.swift App/HuggingFace.swift Tests/main.swift -o "$checkdir/core-tests"
"$checkdir/core-tests"
xcodegen generate
xcodebuild -project AgentRadar.xcodeproj -scheme AgentRadar -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
app=build/Build/Products/Release-iphoneos/AgentRadar.app
test -x "$app/AgentRadar"
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Info.plist" | grep -Fx 4.8.1
/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Info.plist" | grep -Fx 56
test -s "$app/catalog.json"
test -s "$app/Assets.car"
test -s "$app/AppIcon60x60@2x.png"
/usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' "$app/Info.plist" | grep -Fx AppIcon
out=$(mktemp -d)
mkdir "$out/Payload"
ditto "$app" "$out/Payload/AgentRadar.app"
ditto -c -k --keepParent "$out/Payload" AgentRadar.ipa
unzip -tq AgentRadar.ipa
shasum -a 256 AgentRadar.ipa > AgentRadar.ipa.sha256
