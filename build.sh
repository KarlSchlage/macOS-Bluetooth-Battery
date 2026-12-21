#!/bin/zsh
# Builds "Bluetooth Battery.app" and installs it to ~/Applications
set -e
cd "$(dirname "$0")"
APP="build/Bluetooth Battery.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
[[ -f icon/AppIcon.icns ]] || swift icon/make-icon.swift icon/AppIcon.icns
cp icon/AppIcon.icns "$APP/Contents/Resources/"

swiftc -O BluetoothBattery.swift -o "$APP/Contents/MacOS/BluetoothBattery" \
  -framework Cocoa -framework IOKit -framework ServiceManagement -framework IOBluetooth -framework CoreBluetooth

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Bluetooth Battery</string>
  <key>CFBundleIdentifier</key><string>local.bluetoothbattery</string>
  <key>CFBundleExecutable</key><string>BluetoothBattery</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.2.1</string>
  <key>CFBundleVersion</key><string>4</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Bluetooth Battery reads the battery level of headsets that macOS doesn't show it for.</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST

codesign --force --sign - "$APP"

[[ "$1" == "--no-install" ]] && exit 0

mkdir -p ~/Applications
pkill -x BluetoothBattery 2>/dev/null || true
rm -rf ~/Applications/"Bluetooth Battery.app"
cp -R "$APP" ~/Applications/
open ~/Applications/"Bluetooth Battery.app"
echo "Installed and launched ~/Applications/Bluetooth Battery.app"
