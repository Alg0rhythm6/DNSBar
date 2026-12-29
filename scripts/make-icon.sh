#!/bin/zsh
# 重新生成 Resources/AppIcon.icns，并输出 build/icon-preview.png。
set -euo pipefail
cd "${0:A:h}/.."
mkdir -p build
swiftc Sources/DNSBar/Brand.swift scripts/make-icon/main.swift -o build/make-icon
build/make-icon build/AppIcon.iconset build/icon-preview.png
iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
echo "已生成 Resources/AppIcon.icns"
