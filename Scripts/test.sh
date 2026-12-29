#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift test --package-path Packages/LumivoCore
python3 Scripts/integration.py
swiftc -frontend -parse $(find LumivoApp UITests -name '*.swift')
if [[ $(uname -s) == Darwin ]]; then
  python3 Scripts/check-app-product.py
  Scripts/ios.sh test
else
  echo 'Product configuration and XCUITest require macOS and Xcode.'
fi
