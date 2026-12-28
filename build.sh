#!/bin/sh
# Builds "dist/Audio Bridge.app" for Apple silicon and Intel Macs, plus a zip to copy to the other Mac.
set -eu
cd "$(dirname "$0")"

swift build -c release --arch arm64 --arch x86_64
binary="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/AudioBridge"

app="dist/Audio Bridge.app"
rm -rf "$app" "dist/Audio Bridge.zip"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# Swift Package Manager records the oldest supported macOS as the SDK. macOS then shows the app in the
# design of that version, without glass. Record the SDK that was really used.
xcrun vtool -set-build-version macos 14.2 "$(xcrun --show-sdk-version)" -replace \
    -output "$app/Contents/MacOS/AudioBridge" "$binary" 2>/dev/null
cp Info.plist "$app/Contents/"
cp Resources/MenuBarIcon.svg "$app/Contents/Resources/"
xcrun actool Resources/AppIcon.icon --compile "$app/Contents/Resources" --app-icon AppIcon --platform macosx \
    --minimum-deployment-target 14.2 --output-partial-info-plist .build/icon.plist >/dev/null

driver="$app/Contents/Resources/AudioBridge.driver"
mkdir -p "$driver/Contents/MacOS"
cp Resources/Driver-Info.plist "$driver/Contents/Info.plist"
clang -bundle -O2 -Wall -arch arm64 -arch x86_64 -mmacosx-version-min=14.2 -framework CoreFoundation \
    -Wl,-exported_symbol,_AudioBridgeDriverCreate -I Sources/AudioBridgeDriver/include Sources/AudioBridgeDriver/Driver.c \
    -o "$driver/Contents/MacOS/AudioBridge"
codesign --force --sign - "$driver"
# The app checks this before it installs the driver as root: one signature hash per architecture.
requirement=""
for arch in arm64 x86_64; do
    hash="$(codesign -dvvv --arch $arch "$driver" 2>&1 | sed -n 's/^CDHash=//p')"
    requirement="${requirement:+$requirement or }cdhash H\"${hash:?}\""
done
plutil -insert AudioBridgeDriverRequirement -string "$requirement" "$app/Contents/Info.plist"

codesign --force --sign - "$app"
ditto -c -k --keepParent "$app" "dist/Audio Bridge.zip"
echo "Built $app"
