#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "请在 Mac 上运行此脚本。"
  exit 1
fi

swift build -c release

APP="dist/幕连.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp ".build/release/MulianSender" "$APP/Contents/MacOS/幕连"
cp Info.plist "$APP/Contents/Info.plist"
chmod +x "$APP/Contents/MacOS/幕连"
echo "已生成 $APP"
echo "打开后若系统拦截，请在「隐私与安全性」中允许，并授予屏幕录制权限。"
