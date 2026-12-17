#!/usr/bin/env bash
# Build an unsigned IPA on a Mac (requires Xcode + XcodeGen: brew install xcodegen).
# The resulting IPA must be signed before installation, e.g. with 爱思助手
# using your own Apple ID (free personal certificate, valid ~7 days).
set -euo pipefail
cd "$(dirname "$0")/.."

command -v xcodegen >/dev/null || { echo "请先安装 XcodeGen: brew install xcodegen"; exit 1; }
command -v xcodebuild >/dev/null || { echo "请先安装 Xcode"; exit 1; }

base64 -D -i InkPage/Assets.xcassets/AppIcon.appiconset/icon-1024.png.b64 \
  -o InkPage/Assets.xcassets/AppIcon.appiconset/icon-1024.png
xcodegen generate
xcodebuild build \
  -project InkPage.xcodeproj \
  -scheme InkPage \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO

APP_PATH="build/DerivedData/Build/Products/Release-iphoneos/InkPage.app"
rm -rf build/Payload build/InkPage-unsigned.ipa
mkdir -p build/Payload
cp -R "$APP_PATH" build/Payload/
(cd build && zip -r InkPage-unsigned.ipa Payload)
echo "完成: build/InkPage-unsigned.ipa"
echo "下一步: 用爱思助手以你的 Apple ID 签名并安装到 iPad（免费证书约 7 天有效）。"
