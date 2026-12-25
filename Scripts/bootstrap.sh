#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift --version
swift package --package-path Packages/LumivoCore describe >/dev/null
if command -v xcodebuild >/dev/null; then
  xcodebuild -version
  xcodebuild -list -project Lumivo.xcodeproj
fi
