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
identity="${LUMA_SIGN_IDENTITY:--}"
if [[ "${LUMA_RELEASE:-0}" == 1 && ! "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    echo "Publicación detenida. Especifica la huella de la identidad estable." >&2
    exit 1
fi
options=()
if [[ -n "${LUMA_KEYCHAIN:-}" ]]; then options+=(--keychain "$LUMA_KEYCHAIN"); fi
codesign ${options[@]+"${options[@]}"} -s "$identity" -o runtime --entitlements Resources/FotosDeCarpetas.entitlements "$app"
codesign --verify --deep --strict "$app"
if [[ "${LUMA_RELEASE:-0}" == 1 ]]; then
    bash Scripts/verify-upgrade.sh "${LUMA_PREVIOUS_APP:?Falta el bundle anterior}" "$app"
    bash Scripts/check-upgrade.sh
fi
ln -s /Applications "$root/Applications"
echo 'Arrastra Luma a Aplicaciones y ábrela desde allí. Consulta la guía en https://apps.prasoft.es/descargas/luma/' > "$root/Instalar.txt"
version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
hdiutil create -fs HFS+ -volname Luma -srcfolder "$root" -format UDZO "$dest/Luma-$version-arm64.dmg"
echo "$app"
