#!/bin/zsh
# Builds "build/3CS OCR.app". Signs with your Apple Development certificate if there is one,
# so macOS remembers the screen recording permission between builds.
set -e
cd "${0:A:h}"; mkdir -p build; T=$(mktemp -d)
[ build/AppIcon.icns -nt makeicons.swift ] && [ ! art/app-icon.png -nt build/AppIcon.icns ] || { swiftc -O makeicons.swift -o $T/icons; $T/icons art/guy.png build; iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns; }
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 main.swift -o $T/bin
A="build/3CS OCR.app"; rm -rf "$A"; mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
cp $T/bin "$A/Contents/MacOS/3CS OCR"; cp build/AppIcon.icns build/guy.png art/menu.png "$A/Contents/Resources/"
cat > "$A/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>3CS OCR</string>
<key>CFBundleDisplayName</key><string>3CS OCR</string>
<key>CFBundleExecutable</key><string>3CS OCR</string>
<key>CFBundleIdentifier</key><string>com.3catspam.3csocr</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
ID=$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')
codesign --force --sign "${ID:--}" "$A"
codesign --verify --strict "$A" && echo "Built $A (signed: ${ID:+certificate}${ID:-ad hoc})" | sed -E 's/[0-9A-F]{40}//'
