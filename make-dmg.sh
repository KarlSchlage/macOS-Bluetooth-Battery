#!/bin/zsh
# Builds dist/Bluetooth-Battery.dmg: open it and drag the app to Applications.
set -e
cd "$(dirname "$0")"
./build.sh --no-install

STAGE=build/dmg
rm -rf "$STAGE" && mkdir -p "$STAGE" dist
cp -R "build/Bluetooth Battery.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/If it won't open.txt" <<'EOF'
Bluetooth Battery isn't from the App Store, so the first time you open it
macOS may say it can't verify the app.

To open it anyway:
1. Open System Settings → Privacy & Security
2. Scroll down and click "Open Anyway" next to Bluetooth Battery
3. Confirm with your password or Touch ID

You only need to do this once.
EOF

# Disk icon: .VolumeIcon.icns plus the custom-icon flag on the volume
cp icon/AppIcon.icns "$STAGE/.VolumeIcon.icns"
rm -f dist/Bluetooth-Battery.dmg build/rw.dmg
hdiutil create -volname "Bluetooth Battery" -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov build/rw.dmg >/dev/null 2>&1
MNT=$(hdiutil attach build/rw.dmg -nobrowse -noautoopen 2>/dev/null | awk -F'\t' '/Apple_HFS/ {print $NF}')
SetFile -a C "$MNT"
hdiutil detach "$MNT" >/dev/null 2>&1
hdiutil convert build/rw.dmg -format UDZO -o dist/Bluetooth-Battery.dmg >/dev/null 2>&1
rm -f build/rw.dmg
echo "Created dist/Bluetooth-Battery.dmg"
