#!/bin/zsh
# Builds TrackpadBack.app next to this script.
set -e
cd "${0:A:h}"

app=TrackpadBack.app
rm -rf $app
mkdir -p $app/Contents/MacOS

cat > $app/Contents/Info.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>TrackpadBack</string>
    <key>CFBundleIdentifier</key><string>local.trackpadback</string>
    <key>CFBundleExecutable</key><string>TrackpadBack</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

swiftc -O -swift-version 5 main.swift -o $app/Contents/MacOS/TrackpadBack -framework Cocoa
# Pin the requirement to the bundle ID so a rebuild keeps the Accessibility permission.
codesign --force -s - -r='designated => identifier "local.trackpadback"' $app
echo "Built $PWD/$app"
