#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --package-path Packages/LumivoCore -c release
if [[ $(uname -s) == Darwin ]]; then Scripts/ios.sh build; else echo 'iOS build blocked: macOS and Xcode required.'; fi
