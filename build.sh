#!/bin/zsh
# 编译并签名到 build/豆包语音发送.app
set -eu
cd "${0:A:h}"
app="build/豆包语音发送.app"
rm -rf build && mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.zw931173551-oss.DoubaoVoiceSend</string>
<key>CFBundleName</key><string>豆包语音发送</string>
<key>CFBundleDisplayName</key><string>豆包语音发送</string>
<key>CFBundleExecutable</key><string>DoubaoChatSender</string>
<key>CFBundleVersion</key><string>21</string>
<key>CFBundleShortVersionString</key><string>2.1.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.2</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
swiftc -target "$(uname -m)-apple-macos14.2" -O Sources/*.swift -o "$app/Contents/MacOS/DoubaoChatSender"
codesign --force --sign - --identifier io.github.zw931173551-oss.DoubaoVoiceSend --options runtime "$app"
codesign --verify --deep --strict "$app" && echo "built $app"
