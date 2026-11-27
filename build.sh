#!/bin/bash
# MiniMonitor.app 빌드 스크립트
# 네트워크 공유 볼륨에서는 코드 서명이 실패하므로 앱 번들은 로컬 ~/Applications 에 만든다.
set -euo pipefail
cd "$(dirname "$0")"

APP="${1:-$HOME/Applications/MiniMonitor.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"

# 공유 볼륨의 파일 시각이 어긋나면 swiftc가 "modified during the build"로 실패하므로
# 소스를 로컬 임시 폴더로 복사해서 컴파일한다.
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cp main.swift "$TMP/main.swift"
swiftc -O "$TMP/main.swift" -o "$APP/Contents/MacOS/MiniMonitor"

xattr -cr "$APP"
codesign --force --sign - "$APP"
echo "빌드 완료: $APP"
