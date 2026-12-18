#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dest="${1:?output directory}"
root=$(mktemp -d)
app="$root/Luma.app"
mkdir -p "$app/Contents/"{MacOS,Resources}
swiftc -O -whole-module-optimization -target arm64-apple-macosx14.0 -parse-as-library Sources/{App,PhotoCore}/*.swift -o "$app/Contents/MacOS/Luma"
sed 's/$(EXECUTABLE_NAME)/Luma/g;s/$(PRODUCT_BUNDLE_IDENTIFIER)/es.pavlenka.FotosDeCarpetas/g;s/$(MACOSX_DEPLOYMENT_TARGET)/14.0/g' Resources/Info.plist > "$app/Contents/Info.plist"
cp Resources/AppIcon.icns LICENSE "$app/Contents/Resources/"
codesign -s - -o runtime --entitlements Resources/FotosDeCarpetas.entitlements "$app"
codesign --verify --deep --strict "$app"
ln -s /Applications "$root/Applications"
echo 'Arrastra Luma a Aplicaciones y ábrela desde allí. Consulta la guía en https://apps.prasoft.es/descargas/luma/' > "$root/Instalar.txt"
version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
hdiutil create -fs HFS+ -volname Luma -srcfolder "$root" -format UDZO "$dest/Luma-$version-arm64.dmg"
echo "$app"
