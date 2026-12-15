#!/bin/bash
# Build a native, locally signed .app using only Apple's Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"

deployment_target=27.0
sdk_path=$(xcrun --sdk macosx --show-sdk-path)
mkdir -p build
build_stage=$(mktemp -d "$PWD/build/.menustat.XXXXXX")
trap 'rm -rf "$build_stage"' EXIT
app_bundle="$build_stage/menustat.app"
mkdir -p "$app_bundle/Contents/MacOS" "$app_bundle/Contents/Resources" "$app_bundle/Contents/Library/LaunchDaemons"

for source in CPUInfo NetInfo NetProcStats NetHostNames; do
    xcrun --sdk macosx clang -O2 -fobjc-arc -fmodules -Wall -Wextra -Werror \
        -isysroot "$sdk_path" -mmacosx-version-min="$deployment_target" \
        -c "$source.m" -o "$build_stage/$source.o"
done
xcrun --sdk macosx swiftc -O -whole-module-optimization -warnings-as-errors \
    -sdk "$sdk_path" -target "$(uname -m)-apple-macosx$deployment_target" \
    -module-name menustat -import-objc-header menustat-Bridging-Header.h \
    menustat/ProcMonitor.swift menustat/NetworkRowHistory.swift menustat/SystemUsageMonitor.swift menustat/FanHardware.swift \
    menustat/FanService.swift menustat/FanControlProbe.swift menustat/FanController.swift menustat/MouseButtonNavigation.swift menustat/PeripheralBatteryMonitor.swift menustat/AppDelegate.swift \
    "$build_stage/CPUInfo.o" "$build_stage/NetInfo.o" "$build_stage/NetProcStats.o" "$build_stage/NetHostNames.o" \
    -o "$app_bundle/Contents/MacOS/menustat"

# The catalog only contains the app icon. iconutil handles it without actool.
icon_source=menustat/Assets.xcassets/AppIcon.appiconset
icon_set="$build_stage/AppIcon.iconset"
mkdir -p "$icon_set"
cp "$icon_source"/icon_*.png "$icon_set/"
sips -z 16 16 "$icon_source/icon_16x16@2x.png" --out "$icon_set/icon_16x16.png" >/dev/null
sips -z 32 32 "$icon_source/icon_16x16@2x.png" --out "$icon_set/icon_32x32.png" >/dev/null
iconutil -c icns "$icon_set" -o "$app_bundle/Contents/Resources/AppIcon.icns"

plist="$app_bundle/Contents/Info.plist"
cp menustat/Info.plist "$plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable menustat' "$plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.tauon.menustat' "$plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName menustat' "$plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIconFile AppIcon.icns' "$plist"
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $deployment_target" "$plist"
# Give Service Management/LaunchServices a real update version, rather than
# caching the signing identity of every local rebuild as bundle version 1.
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%s)" "$plist"
/usr/libexec/PlistBuddy -c "Add :MenustatBuildDate string $(date +%Y%m%d-%H%M)" "$plist"
plutil -lint "$plist"
cp menustat/com.tauon.menustat.fans.plist "$app_bundle/Contents/Library/LaunchDaemons/"
signing_options=(--timestamp=none)
if [[ -n "${MENUSTAT_SIGN_KEYCHAIN:-}" ]]; then signing_options+=(--keychain "$MENUSTAT_SIGN_KEYCHAIN"); fi
codesign --force --sign "${MENUSTAT_SIGN_IDENTITY:--}" "${signing_options[@]}" "$app_bundle"
codesign --verify --strict "$app_bundle"

# Privacy permissions are tied to the installed app's designated requirement.
installed=/Applications/menustat.app
if [[ -d "$installed" ]]; then
    requirement=$(codesign -dr - "$installed" 2>&1 | sed -n 's/^designated => //p')
    if [[ -n "$requirement" ]] && ! codesign --verify -R "=$requirement" "$app_bundle" 2>/dev/null; then
        echo "Warning: this build changes menustat's signing identity. Input Monitoring, Accessibility and the fan helper may lose approval." >&2
        echo "Use the installed app's Apple Development or Developer ID Application identity via MENUSTAT_SIGN_IDENTITY before replacing it." >&2
    fi
fi

# Replace only after compilation, packaging, and signing have succeeded.
if [[ -e build/menustat.app ]]; then
    mv build/menustat.app "$build_stage/previous.app"
fi
mv "$app_bundle" build/menustat.app
echo "Built $PWD/build/menustat.app"
echo 'Run with: open build/menustat.app'
