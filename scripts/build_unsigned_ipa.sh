#!/bin/bash
# 서명 안 된 IPA를 만든다. Sideloadly가 설치할 때 내 Apple ID로 서명한다.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

[ -d Trackpad.xcodeproj ] || xcodegen generate

BUILD="$ROOT/build"
rm -rf "$BUILD"
mkdir -p "$BUILD"

xcodebuild \
  -project Trackpad.xcodeproj \
  -scheme Trackpad \
  -configuration Release \
  -sdk iphoneos \
  -archivePath "$BUILD/Trackpad.xcarchive" \
  -derivedDataPath "$BUILD/DerivedData" \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  archive

APP="$BUILD/Trackpad.xcarchive/Products/Applications/Trackpad.app"
mkdir -p "$BUILD/stage/Payload"
cp -R "$APP" "$BUILD/stage/Payload/"
(cd "$BUILD/stage" && zip -qry "$BUILD/Trackpad-unsigned.ipa" Payload)
echo "IPA: $BUILD/Trackpad-unsigned.ipa"
