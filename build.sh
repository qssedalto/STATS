#!/bin/sh
set -eu
cd "$(dirname "$0")"
output="${1:-$PWD/build}"
app="$output/KeyCat Stats.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$output/module-cache" "$output/generated"
/opt/homebrew/bin/python3 prepare-source.py "$PWD/vendor/KeyCat" "$output/generated"
install -m 644 "$output/generated/InputNames.json" "$app/Contents/Resources/InputNames.json"
swiftc -O -module-cache-path "$output/module-cache" -parse-as-library \
    -target arm64-apple-macosx26.0 ClipboardAgent.swift "$output/generated/ClipboardArchive.swift" \
    -lsqlite3 -o "$app/Contents/MacOS/ClipboardAgent"
codesign --force --sign - "$app/Contents/MacOS/ClipboardAgent"
swiftc -O -module-cache-path "$output/module-cache" -parse-as-library \
    -target arm64-apple-macosx26.0 StatsApp.swift collector/*.swift \
    -framework Carbon -framework Cocoa -framework IOKit -framework GameController -framework ServiceManagement -lsqlite3 -o "$app/Contents/MacOS/KeyCatStats"
install -m 644 stats.py "$app/Contents/Resources/stats.py"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.local.keycatstats</string>
    <key>CFBundleName</key><string>KeyCat Stats</string>
    <key>CFBundleDisplayName</key><string>STATS 独立统计</string>
    <key>CFBundleExecutable</key><string>KeyCatStats</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>2.0</string>
    <key>CFBundleVersion</key><string>3</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
/usr/bin/xattr -cr "$app"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
