#!/bin/zsh
# Собирает QuickTranslate.app и кладёт в ~/Applications. Запуск: ./build.sh [--run]
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --product QuickTranslate 2>&1 | grep -v "search path" || true
BIN=".build/release/QuickTranslate"
[[ -x "$BIN" ]] || { echo "сборка не удалась"; exit 1; }

APP="$HOME/Applications/QuickTranslate.app"
mkdir -p "$HOME/Applications"
pkill -x QuickTranslate 2>/dev/null || true
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/QuickTranslate"

ICONSET="$(mktemp -d)/AppIcon.iconset"
"$BIN" --render-icon "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>QuickTranslate</string>
    <key>CFBundleDisplayName</key><string>QuickTranslate</string>
    <key>CFBundleIdentifier</key><string>ru.ilya.quicktranslate</string>
    <key>CFBundleExecutable</key><string>QuickTranslate</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.2.0</string>
    <key>CFBundleVersion</key><string>2</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Постоянная локальная подпись: иначе после каждой сборки macOS забывает выданный «Универсальный доступ».
if security find-identity -p codesigning | grep -q "QuickTranslate Local"; then
    codesign --force --sign "QuickTranslate Local" "$APP" >/dev/null
else
    codesign --force --sign - "$APP" >/dev/null
fi
echo "готово: $APP"

if [[ "${1:-}" == "--run" ]]; then
    open "$APP" --args --show
fi
