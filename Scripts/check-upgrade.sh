#!/bin/bash
# Interactive release gate. Only grant the generated Photos folder.
set -euo pipefail
cd "$(dirname "$0")/.."
identity="${LUMA_SIGN_IDENTITY:?Signing identity required}"
keychain=()
if [[ -n "${LUMA_KEYCHAIN:-}" ]]; then keychain+=(--keychain "$LUMA_KEYCHAIN"); fi
lab=$(mktemp -d)
lab=$(cd "$lab" && pwd -P)
id="es.prasoft.LumaAccessLab$(uuidgen | tr -d '-')"
mkdir "$lab/Photos"
cp docs/icon.png "$lab/Photos/sample.png"
swiftc Scripts/GrantFixture.swift -o "$lab/grant"
swiftc -whole-module-optimization -D LUMA_INTEGRATION -parse-as-library Sources/{App,PhotoCore}/*.swift Scripts/AccessUpgrade.swift -o "$lab/test"
for i in 1 2 3; do
  a="$lab/$i.app"
  mkdir -p "$a/Contents/MacOS"
  tool=test
  if [[ $i == 1 ]]; then tool=grant; fi
  cp "$lab/$tool" "$a/Contents/MacOS/LumaAccessLab"
  sed "s/\$(EXECUTABLE_NAME)/LumaAccessLab/g;s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$id/g;s/\$(MACOSX_DEPLOYMENT_TARGET)/14.0/g" Resources/Info.plist > "$a/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "$i" "$a/Contents/Info.plist"
  plutil -replace CFBundleName -string LumaAccessLab "$a/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string LumaAccessLab "$a/Contents/Info.plist"
  codesign ${keychain[@]+"${keychain[@]}"} -f -o runtime -s "$identity" --entitlements Resources/FotosDeCarpetas.entitlements "$a"
done
bash Scripts/verify-upgrade.sh "$lab/2.app" "$lab/3.app"
echo "Authorize only $lab/Photos"
"$lab/1.app/Contents/MacOS/LumaAccessLab" "$lab/Photos" grant
"$lab/2.app/Contents/MacOS/LumaAccessLab" seed
"$lab/3.app/Contents/MacOS/LumaAccessLab" upgrade
