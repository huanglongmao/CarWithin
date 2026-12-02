#!/bin/bash
# Build the iPhone application and package it for subsequent device signing.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
output="$root/build/CarWithin-WHM-unsigned.ipa"
if [[ "$(uname -s)" != Darwin ]] || ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    echo "需要在已安装 Xcode 和 iPhoneOS SDK 的 Mac 上运行此脚本。" >&2
    exit 1
fi
mkdir -p "$root/build"
stage="$(mktemp -d "$root/build/ipa.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
export TDS_BUNDLE_IDENTIFIER="${TDS_BUNDLE_IDENTIFIER:-com.hanlinzhou.SameDeviceCarPlayPoC}"
python3 "$root/Tools/generate_project.py"
xcodebuild -project "$root/TDSCarKit.xcodeproj" -scheme TDSCarKit \
    -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
    -derivedDataPath "$root/build/iphoneos" CODE_SIGNING_ALLOWED=NO build
app="$root/build/iphoneos/Build/Products/Release-iphoneos/TDSCarKit.app"
executable="$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$app/Info.plist")"
xcrun lipo "$app/$executable" -verify_arch arm64
mkdir "$stage/Payload"
ditto "$app" "$stage/Payload/TDSCarKit.app"
(cd "$stage" && ditto -c -k --norsrc --keepParent Payload output.ipa)
unzip -tq "$stage/output.ipa"
mv -f "$stage/output.ipa" "$output"
echo "已生成 $output"
