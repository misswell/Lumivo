#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
xcodebuild -list -project Lumivo.xcodeproj
device=$(xcrun simctl list devices available -j | python3 -c '
import json,sys,re
devices=json.load(sys.stdin)["devices"]
versions=sorted(((tuple(map(int,k.split("iOS-")[-1].split("-"))),v) for k,v in devices.items() if re.search(r"iOS-\d+(-\d+)*$",k)),reverse=True)
print(next((d["udid"] for version,group in versions if version[0]>=18 for d in group if d["name"].startswith("iPhone") and d["isAvailable"]),""))')
test -n "$device" || { echo 'Install an iPhone simulator (iOS 18+).' >&2; exit 1; }
xcodebuild -project Lumivo.xcodeproj -scheme Lumivo -destination "platform=iOS Simulator,id=$device" CODE_SIGNING_ALLOWED=NO "$@"
