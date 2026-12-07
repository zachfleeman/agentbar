#!/bin/bash
# Build build/<Name>.app: the menu bar app (LSUIElement, no Dock icon) with
# the `agentbar` CLI in Contents/Resources/bin (not Contents/MacOS: on a
# case-insensitive volume `agentbar` would overwrite the `AgentBar` executable)
# and the marks' resource bundle.
# The app name comes from AppInfo.name in Sources/AgentBarApp/AppInfo.swift, so
# a rename is that one line.
# Signing: the "macwm local signing" identity if it's in the keychain, else
# ad hoc. AGENTBAR_SIGN_IDENTITY overrides. AGENTBAR_SCRATCH sets the build dir.
set -euo pipefail
cd "$(dirname "$0")/.."
NAME=$(sed -n 's/^ *static let name = "\(.*\)"$/\1/p' Sources/AgentBarApp/AppInfo.swift | head -1)
BUNDLE_ID=$(sed -n 's/^ *static let bundleId = "\(.*\)"$/\1/p' Sources/AgentBarApp/AppInfo.swift | head -1)
NAME=${NAME:-AgentBar}
BUNDLE_ID=${BUNDLE_ID:-dev.agentbar}
VERSION=${AGENTBAR_VERSION:-$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null | sed 's/^v//' || true)}
VERSION=${VERSION:-0.1.0}
SCRATCH_OPTS=()
[ -n "${AGENTBAR_SCRATCH:-}" ] && SCRATCH_OPTS=(--scratch-path "$AGENTBAR_SCRATCH")
swift build -c release ${SCRATCH_OPTS[@]+"${SCRATCH_OPTS[@]}"} --product AgentBarApp
swift build -c release ${SCRATCH_OPTS[@]+"${SCRATCH_OPTS[@]}"} --product agentbar
BIN=$(swift build -c release ${SCRATCH_OPTS[@]+"${SCRATCH_OPTS[@]}"} --show-bin-path)

APP="build/$NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/bin"
cp "$BIN/AgentBarApp" "$APP/Contents/MacOS/$NAME"
cp "$BIN/agentbar" "$APP/Contents/Resources/bin/agentbar"
# SwiftPM names the resource bundle <package>_<target>.bundle.
shopt -s nullglob
for b in "$BIN"/*_AgentBarApp.bundle; do cp -R "$b" "$APP/Contents/Resources/"; done
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundleDisplayName</key><string>$NAME</string>
    <key>CFBundleExecutable</key><string>$NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$(git rev-list --count HEAD 2>/dev/null || echo 1)</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
identities=$(security find-identity -p codesigning)   # not piped into grep -q: with pipefail that can fail
if [ -z "${AGENTBAR_SIGN_IDENTITY:-}" ] && [[ "$identities" == *'"macwm local signing"'* ]]; then
    AGENTBAR_SIGN_IDENTITY="macwm local signing"
fi
# Nested code first, then the app.
codesign --force --sign "${AGENTBAR_SIGN_IDENTITY:--}" --identifier "$BUNDLE_ID.cli" "$APP/Contents/Resources/bin/agentbar"
for b in "$APP"/Contents/Resources/*.bundle; do codesign --force --sign "${AGENTBAR_SIGN_IDENTITY:--}" "$b"; done
codesign --force --sign "${AGENTBAR_SIGN_IDENTITY:--}" --identifier "$BUNDLE_ID" "$APP"
echo "built $APP $VERSION (signed: ${AGENTBAR_SIGN_IDENTITY:-ad hoc})"
