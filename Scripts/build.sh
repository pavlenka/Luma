#!/bin/zsh
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
delivery_dir="${1:-$(dirname "$project_dir")}"
# Build outside iCloud Drive: File Provider can attach FinderInfo to .app bundles
# while Xcode is signing them, causing a resource-fork signing error.
build_dir="$(mktemp -d "${TMPDIR%/}/FotosDeCarpetas-build.XXXXXX")"
mkdir -p "$delivery_dir"
xcodebuild -project "$project_dir/FotosDeCarpetas.xcodeproj" \
  -scheme FotosDeCarpetas -configuration Release -derivedDataPath "$build_dir" build
app_source="$build_dir/Build/Products/Release/Luma.app"
codesign --verify --deep --strict "$app_source"
ditto -c -k --norsrc --keepParent "$app_source" "$delivery_dir/Luma-macOS.zip"
echo "Aplicación firmada: $app_source"
echo "ZIP: $delivery_dir/Luma-macOS.zip"
echo "Compilación y símbolos: $build_dir"
