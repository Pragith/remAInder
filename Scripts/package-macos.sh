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
work="$(mktemp -d "$PWD/dist/.remainder-release.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/image"

xcodebuild -project RemAInder.xcodeproj -scheme RemAInder -configuration Release \
    -derivedDataPath build -destination 'generic/platform=macOS' \
    ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY="$identity" build

app="$work/image/remAInder.app"
ditto build/Build/Products/Release/remAInder.app "$app"
info="$app/Contents/Info.plist"
name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info")"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info")"
[[ "$name" == remAInder ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$info")" == remAInder ]]
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
architectures="$(lipo -archs "$app/Contents/MacOS/$name")"
[[ " $architectures " == *" arm64 "* && " $architectures " == *" x86_64 "* ]]
codesign --verify --strict --verbose=2 "$app"
ln -s /Applications "$work/image/Applications"

filename="remAInder-v$version-macOS.dmg"
image="$work/$filename"
hdiutil makehybrid -hfs -hfs-volume-name remAInder -o "$work/filesystem.dmg" "$work/image"
hdiutil convert "$work/filesystem.dmg" -format UDZO -o "$image"

if [[ -n "$profile" ]]; then
    codesign --sign "$identity" --timestamp "$image"
    xcrun notarytool submit "$image" --keychain-profile "$profile" --wait
    xcrun stapler staple "$image"
    xcrun stapler validate "$image"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
fi

hdiutil verify "$image"
mv -f "$image" "dist/$filename"
(cd dist && shasum -a 256 "$filename" > "$filename.sha256" && cat "$filename.sha256")
