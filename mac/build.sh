#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "请在 Mac 上运行此脚本。"
  exit 1
fi

swift build -c release

APP="dist/幕连投屏.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/release/MulianSender" "$APP/Contents/MacOS/幕连投屏"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
chmod +x "$APP/Contents/MacOS/幕连投屏"
codesign --force --deep --sign - "$APP"

DMG="dist/幕连投屏安装包.dmg"
rm -f "$DMG"
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "幕连投屏" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"

echo "已生成 $APP"
echo "已生成 $DMG"
echo "打开安装包，把「幕连投屏」拖到「应用程序」。首次打开请在「隐私与安全性」里允许，并授予屏幕录制权限。"
