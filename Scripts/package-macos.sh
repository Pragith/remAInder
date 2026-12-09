#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

identity="${DEVELOPER_ID_APPLICATION:--}"
profile="${NOTARY_PROFILE:-}"
if [[ "$identity" == "-" && -n "$profile" ]]; then
  echo "Notarization requires a Developer ID Application identity." >&2
  exit 2
fi

mkdir -p dist
xcodebuild -project RemAInder.xcodeproj -scheme RemAInder -configuration Release \
  -derivedDataPath build -destination 'generic/platform=macOS' \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY="$identity" build

app=dist/RemAInder.app
ditto build/Build/Products/Release/RemAInder.app "$app"
codesign --verify --strict --verbose=2 "$app"

if [[ -n "$profile" ]]; then
  temporary="$(mktemp -d)"
  trap 'rm -rf "$temporary"' EXIT
  ditto -c -k --keepParent "$app" "$temporary/RemAInder.zip"
  xcrun notarytool submit "$temporary/RemAInder.zip" --keychain-profile "$profile" --wait
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  spctl --assess --type execute --verbose=2 "$app"
fi

archive="dist/RemAInder-macOS.zip"
rm -f "$archive"
ditto -c -k --keepParent "$app" "$archive"
shasum -a 256 "$archive"
