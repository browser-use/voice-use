#!/bin/bash
# Zips dist/Voice Use.app into dist/VoiceUse-<version>.zip for a release. Run scripts/build.sh first.
#   scripts/package.sh [VERSION]     (default: the app's CFBundleShortVersionString)
# Notarization needs a Developer ID Application identity (scripts/build.sh with CODESIGN_IDENTITY set to it) and a
# notarytool keychain profile: xcrun notarytool store-credentials NAME ... then NOTARY_PROFILE=NAME scripts/package.sh.
# Without NOTARY_PROFILE the zip is not notarized: Gatekeeper blocks it on other Macs until the user allows it.
set -eo pipefail
cd "$(dirname "$0")/.."
app="dist/Voice Use.app"
[ -d "$app" ] || { echo "no $app: run scripts/build.sh first"; exit 1; }
version="${1:-$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist")}"
zip="dist/VoiceUse-$version.zip"
rm -f "$zip"
ditto -c -k --keepParent "$app" "$zip"

# ---- Notarize (only when NOTARY_PROFILE is set; needs a Developer ID signature, not Apple Development) ----
if [ -n "$NOTARY_PROFILE" ]; then
  xcrun notarytool submit "$zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$app"
  # The zip was made before stapling: zip again so the ticket ships inside the app.
  rm -f "$zip"
  ditto -c -k --keepParent "$app" "$zip"
  echo "notarized and stapled"
else
  echo "not notarized (set NOTARY_PROFILE to notarize)"
fi
echo "packaged $zip"
