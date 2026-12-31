#!/bin/bash
# Builds SideGlass.app, puts it in the Applications folder inside your home folder, and opens it.
cd "$(dirname "$0")" || exit 1
exec > >(tee build.log) 2>&1
echo "macOS $(sw_vers -productVersion) $(uname -m)"
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Apple's Command Line Tools are needed. A window will offer to install them."
  echo "Run this again when that has finished."
  xcode-select --install
  exit 1
fi
swiftc --version 2>&1 | head -1
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
A="$W/SideGlass.app"; T="$(uname -m)-apple-macos13.0"
mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"

echo "Compiling (about a minute)…"
for f in VirtualDisplay Viewer; do
  clang -fobjc-arc -O2 -target "$T" -c $f.m -o "$W/$f.o" || { echo "BUILD FAILED"; exit 1; }
done
swiftc -O -swift-version 5 -suppress-warnings -parse-as-library -target "$T" -import-objc-header Bridge.h \
  Sources/*.swift "$W"/*.o -framework AppKit -framework AVFoundation -framework CoreMedia -o "$A/Contents/MacOS/SideGlass" || { echo "BUILD FAILED"; exit 1; }

cat > "$A/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>SideGlass</string>
<key>CFBundleIdentifier</key><string>local.sideglass.app</string>
<key>CFBundleExecutable</key><string>SideGlass</string>
<key>CFBundleIconFile</key><string>SideGlass</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.4</string>
<key>CFBundleVersion</key><string>5</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>SideGlass sends your second screen to your Windows laptop over your own network.</string>
</dict></plist>
P
I="$W/SideGlass.iconset"; mkdir "$I"
for s in 16 32 128 256 512; do
  sips -z $s $s icon.png --out "$I/icon_${s}x${s}.png" >/dev/null 2>&1
  sips -z $((s * 2)) $((s * 2)) icon.png --out "$I/icon_${s}x${s}@2x.png" >/dev/null 2>&1
done
iconutil -c icns "$I" -o "$A/Contents/Resources/SideGlass.icns" || echo "(The icon could not be made. The app still works.)"
codesign --force --sign - "$A" || { echo "SIGNING FAILED"; exit 1; }

killall SideGlass 2>/dev/null; sleep 0.5
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/SideGlass.app"
ditto "$A" "$HOME/Applications/SideGlass.app"
# macOS ties the permission to the exact build, so clear the old entry and let it ask again.
tccutil reset ScreenCapture local.sideglass.app >/dev/null 2>&1
open "$HOME/Applications/SideGlass.app"
echo "BUILD OK: ~/Applications/SideGlass.app"
