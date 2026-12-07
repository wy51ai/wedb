#!/bin/bash
# Builds WeDB.app into ./dist.
# Usage: scripts/build-app.sh [debug|release]
# Env:
#   VERSION        CFBundleShortVersionString (default: 1.0.0)
#   BUILD_NUMBER   CFBundleVersion (default: 1)
#   SIGN_IDENTITY  codesign identity (default: "-" for ad-hoc signing)
#   UNIVERSAL      set to 1 to build an arm64 + x86_64 universal binary
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

BUILD_FLAGS=(-c "$CONFIG" --product WeDB)
if [ "${UNIVERSAL:-0}" = "1" ]; then
  BUILD_FLAGS+=(--arch arm64 --arch x86_64)
fi

swift build "${BUILD_FLAGS[@]}"
BIN="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)/WeDB"

APP="dist/WeDB.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/WeDB"

if [ ! -f dist/AppIcon.icns ]; then
  ICON_TMP="$(mktemp -d)"
  trap 'rm -rf "$ICON_TMP"' EXIT
  ICONSET="$ICON_TMP/AppIcon.iconset"
  mkdir -p "$ICONSET"
  swift scripts/make-icon.swift "$ICONSET"
  iconutil -c icns "$ICONSET" -o dist/AppIcon.icns
fi
cp dist/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

for DOC in LICENSE THIRD_PARTY_LICENSES.md; do
  if [ -f "$DOC" ]; then
    cp "$DOC" "$APP/Contents/Resources/$DOC"
  fi
done

# Declaring both localizations lets AppKit localize its own menu items (Edit, Window, Quit…) for the chosen language.
for LPROJ in en zh-Hans; do
  mkdir -p "$APP/Contents/Resources/$LPROJ.lproj"
  printf '"CFBundleName" = "WeDB";\n' > "$APP/Contents/Resources/$LPROJ.lproj/InfoPlist.strings"
done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>WeDB</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string></array>
    <key>CFBundleDisplayName</key><string>WeDB</string>
    <key>CFBundleIdentifier</key><string>dev.wyai.wedb</string>
    <key>CFBundleExecutable</key><string>WeDB</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSHumanReadableCopyright</key><string>Copyright © 2026 WeDB Contributors. MIT License.</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST

if [ "$SIGN_IDENTITY" = "-" ]; then
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
else
  codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
fi
echo "Built $APP (v${VERSION}, id: dev.wyai.wedb)"
