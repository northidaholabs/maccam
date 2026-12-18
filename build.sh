#!/bin/zsh
# Builds build/MacCam.app
set -euo pipefail
cd "${0:A:h}"
app=build/MacCam.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
xcrun swiftc -O -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macosx14.0" \
  Sources/*.swift Shared/*.swift -o "$app/Contents/MacOS/MacCam"
# Sign with a local certificate when there is one, so macOS keeps the camera permission across rebuilds.
# Without it the app is signed ad hoc and macOS asks again after every build.
identity="${MACCAM_SIGN:-MacCam Local Signing}"
if security find-identity -p codesigning | grep -q "\"$identity\""; then
  codesign --force --sign "$identity" "$app"
else
  codesign --force --sign - "$app"
fi
echo "Built $PWD/$app"
