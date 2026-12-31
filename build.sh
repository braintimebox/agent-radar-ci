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
test -s "$app/catalog.json"
out=$(mktemp -d)
mkdir "$out/Payload"
ditto "$app" "$out/Payload/AgentRadar.app"
ditto -c -k --keepParent "$out/Payload" AgentRadar.ipa
unzip -tq AgentRadar.ipa
shasum -a 256 AgentRadar.ipa > AgentRadar.ipa.sha256
