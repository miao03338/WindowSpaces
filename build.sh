#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
# Local builds use an explicit ad-hoc mode, independent of the login keychain.
case "${1:-}" in
  --local)
    identity="-"
    dest="build/local/空间.app"
    ;;
  ""|--development)
    identity=$(/usr/bin/security find-identity -v -p codesigning | awk '/Apple Development:/{print $2}')
    if ! [[ "$identity" =~ ^[[:xdigit:]]{40}$ ]]; then
        echo '需要唯一可用的 Apple Development 身份。本机试用请运行 bash build.sh --local。' >&2
        exit 3
    fi
    dest="build/空间.app"
    ;;
  *) echo 'Usage: bash build.sh [--local|--development]' >&2; exit 2 ;;
esac
mkdir -p "$dest/Contents/MacOS" "$dest/Contents/Resources" build/Spaces.iconset
cp Info.plist "$dest/Contents/Info.plist"
swift Icon.swift build/Spaces.iconset
iconutil -c icns build/Spaces.iconset -o "$dest/Contents/Resources/Spaces.icns"
clang -mmacosx-version-min=14.0 -fobjc-arc -O2 -c src/DesktopBridge.m -o build/DesktopBridge.o
swiftc -import-objc-header src/DesktopBridge.h build/DesktopBridge.o -target "$(uname -m)-apple-macos14.0" -whole-module-optimization -O src/*.swift -o "$dest/Contents/MacOS/WindowSpaces"
/usr/bin/codesign --force --sign "$identity" --timestamp=none "$dest"
if [[ "$identity" == "-" ]]; then
    /usr/bin/codesign --verify --deep --strict "$dest"
    echo "本机构建完成 $dest"
    exit 0
fi
installed=/Applications/空间.app
if [[ -e "$installed" ]] && ! /usr/bin/codesign -dv "$installed" 2>&1 | grep '^Signature=adhoc$' >/dev/null; then
    bash verify-signing.sh "$installed" "$dest"
else
    bash verify-signing.sh "$dest"
fi
