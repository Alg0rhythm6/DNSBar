#!/bin/zsh
# 构建并签名 build/DNSBar.app。可用 SIGN_IDENTITY 指定证书。
set -euo pipefail
cd "${0:A:h}"
identity="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Developer ID Application|Apple Development/{print $2; exit}')}"
if [[ -z "$identity" ]]; then echo "没有可用的开发者签名证书，无法使用管理员辅助程序" >&2; exit 1; fi
# 写入真实的 SDK 版本；SwiftPM 默认写成最低系统版本，系统会因此使用旧版外观和动画。
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
sdk="$(xcrun --sdk macosx --show-sdk-version)"
flags=(-c release -Xlinker -platform_version -Xlinker macos -Xlinker 27.0 -Xlinker "$sdk")
swift build $flags
bin="$(swift build $flags --show-bin-path)"
if ! vtool -show-build "$bin/DNSBar" | grep -q "sdk $sdk"; then echo "SDK 版本没有正确写入" >&2; exit 1; fi
app=build/DNSBar.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Library/LaunchDaemons"
cp "$bin/DNSBar" "$bin/DNSBarHelper" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
cp -R Resources/en.lproj Resources/zh-Hans.lproj "$app/Contents/Resources/"
plutil -lint -s Resources/*.lproj/InfoPlist.strings
cp Resources/io.local.dnsbar.helper.plist "$app/Contents/Library/LaunchDaemons/"
plutil -lint -s "$app/Contents/Info.plist" "$app/Contents/Library/LaunchDaemons/"*.plist
codesign --force --options runtime --timestamp=none --identifier io.local.dnsbar.helper --sign "$identity" "$app/Contents/MacOS/DNSBarHelper"
codesign --force --options runtime --timestamp=none --entitlements Resources/DNSBar.entitlements --sign "$identity" "$app"
codesign --verify --strict --deep "$app"
echo "已生成 $PWD/$app"
