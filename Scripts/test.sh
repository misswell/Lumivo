#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift test --package-path Packages/LumivoCore
python3 Scripts/integration.py
swiftc -frontend -parse $(find LumivoApp UITests -name '*.swift')
if [[ $(uname -s) == Darwin ]]; then Scripts/ios.sh test; else echo 'XCUITest blocked: macOS and Xcode required.'; fi
