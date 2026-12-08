#!/bin/bash
# Builds dist/Voice Use.app (release, universal) and signs it. Pass a version (default: git describe).
# Signing: $CODESIGN_IDENTITY, else the first "Apple Development" identity in the keychain. A real identity keeps
# the Accessibility and Microphone grants across updates; ALLOW_ADHOC=1 signs ad hoc (grants re-prompt per build).
# Hardened runtime with the audio-input entitlement: without it macOS denies the microphone without a prompt.
set -eo pipefail
cd "$(dirname "$0")/.."
version="${1:-$(git describe --tags --always 2>/dev/null || echo dev)}"
arch="--arch arm64 --arch x86_64"
bin="$(swift build -c release $arch --show-bin-path)/VoiceUse"
rm -f "$bin"
swift build -c release $arch 2>&1 | grep -E "error|Build complete" || true
[ -x "$bin" ] || { echo "build failed: no $bin"; exit 1; }
app="dist/Voice Use.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/VoiceUse"
sed "s/VERSION/$version/g" Resources/Info.plist > "$app/Contents/Info.plist"
cp scripts/replace-wispr.sh scripts/import-wispr.sh "$app/Contents/Resources/"
echo "APPL????" > "$app/Contents/PkgInfo"
# (|| true: with set -e a keychain without identities would end the script here, silently.)
identity="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | grep -o '"Apple Development[^"]*"' | head -1 | tr -d '"' || true)}"
if [ -z "$identity" ]; then
  [ "$ALLOW_ADHOC" = 1 ] && identity="-" || { echo "no Apple Development identity in the keychain; set CODESIGN_IDENTITY, or ALLOW_ADHOC=1 for a local build"; exit 1; }
fi
codesign --force --sign "$identity" --options runtime --timestamp=none --entitlements Resources/VoiceUse.entitlements --identifier com.browser-use.voice-use "$app" 2>&1 | grep -v "replacing existing signature" || true
codesign --verify --deep --strict "$app"
codesign -d --entitlements - "$app" 2>/dev/null | grep -q "audio-input" || { echo "audio-input entitlement missing"; exit 1; }
echo "built $app $version, signed: $identity"
