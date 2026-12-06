#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."

if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcodebuild -version > /dev/null 2>&1; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

package="$PWD/.build/products/WristMic-Development.pkg"
if [[ ! -f "$package" ]]; then
    printf 'Build the products with Scripts/build.sh first.\n' >&2
    exit 1
fi
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/wristmic-test.XXXXXX")"
trap 'rm -rf -- "$test_dir"' EXIT
pkgutil --expand-full "$package" "$test_dir/package"

driver="$test_dir/package/Payload/Library/Audio/Plug-Ins/HAL/WristMicAudio.driver"
app="$test_dir/package/Payload/Applications/WristMicMac.app"
codesign --verify --strict "$driver"
codesign --verify --strict "$app"
test -x "$test_dir/package/Scripts/postinstall"
/bin/sh -n "$test_dir/package/Scripts/postinstall"
/bin/sh -n "$app/Contents/Resources/WristMicMaintenance.sh"
xcrun clang -std=c17 -Wall -Wextra -Werror Tests/DriverSmoke.c -framework CoreFoundation -o "$test_dir/DriverSmoke"
"$test_dir/DriverSmoke" "$driver/Contents/MacOS/WristMicAudio"

xcrun swiftc Sources/Shared/*.swift Sources/Mac/Receiver.swift Tests/LinkSmoke.swift -o "$test_dir/LinkSmoke"
"$test_dir/LinkSmoke"

xcrun swiftc Sources/Shared/*.swift Tests/PairingSmoke.swift -o "$test_dir/PairingSmoke"
"$test_dir/PairingSmoke"

xcrun swiftc Sources/Shared/*.swift Sources/Mac/PairingServer.swift Tests/LanDiscoverySmoke.swift -o "$test_dir/LanDiscoverySmoke"
"$test_dir/LanDiscoverySmoke"
