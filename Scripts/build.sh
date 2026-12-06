#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."

if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcodebuild -version > /dev/null 2>&1; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

build="$PWD/.build"
configuration=Release
products="$build/products"
mkdir -p "$products"

xcodebuild -quiet -workspace WristMic.xcworkspace -scheme WristMicMac -configuration "$configuration" \
    -destination 'generic/platform=macOS' -derivedDataPath "$build/mac" build
xcodebuild -quiet -workspace WristMic.xcworkspace -scheme WristMicAudio -configuration "$configuration" \
    -destination 'generic/platform=macOS' -derivedDataPath "$build/driver" build
xcodebuild -quiet -workspace WristMic.xcworkspace -scheme WristMicWatch -configuration "$configuration" \
    -destination 'generic/platform=watchOS' -derivedDataPath "$build/watch" CODE_SIGNING_ALLOWED=NO build

app="$build/mac/Build/Products/Release/WristMicMac.app"
driver="$build/driver/Build/Products/Release/WristMicAudio.driver"
staging="$(mktemp -d "${TMPDIR:-/tmp}/wristmic-installer.XXXXXX")"
manifest="$staging-components.plist"
trap 'rm -rf -- "$staging"; rm -f -- "$manifest"' EXIT
mkdir -p "$staging/Applications" "$staging/Library/Audio/Plug-Ins/HAL"
ditto --norsrc --noextattr --noqtn "$app" "$staging/Applications/WristMicMac.app"
ditto --norsrc --noextattr --noqtn "$driver" "$staging/Library/Audio/Plug-Ins/HAL/WristMicAudio.driver"
codesign --verify --strict "$staging/Applications/WristMicMac.app"
codesign --verify --strict "$staging/Library/Audio/Plug-Ins/HAL/WristMicAudio.driver"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")"
pkgbuild --analyze --root "$staging" "$manifest"
for index in 0 1; do
    /usr/libexec/PlistBuddy -c "Set :$index:BundleIsRelocatable false" "$manifest" 2>/dev/null ||
        /usr/libexec/PlistBuddy -c "Add :$index:BundleIsRelocatable bool false" "$manifest"
done
pkgbuild --root "$staging" --component-plist "$manifest" --scripts "$PWD/Scripts/Installer" \
    --install-location / --ownership recommended \
    --identifier com.wristmic.mac.installer --version "$version" "$products/WristMic-Development.pkg"

printf '\nMac package: %s\nWatch device build (unsigned): %s\n' \
    "$products/WristMic-Development.pkg" "$build/watch/Build/Products/Release-watchos/WristMicWatch.app"
