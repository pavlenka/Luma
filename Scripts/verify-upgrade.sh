#!/bin/bash
set -euo pipefail
old="${1:?previous app}"
new="${2:?candidate app}"
readkey() { plutil -extract "$2" raw "$1/Contents/Info.plist"; }
test "$(readkey "$old" CFBundleIdentifier)" = "$(readkey "$new" CFBundleIdentifier)"
test "$(readkey "$old" CFBundleVersion)" -lt "$(readkey "$new" CFBundleVersion)"
for bundle in "$old" "$new"; do
  codesign --verify --deep --strict "$bundle"
  codesign -d --entitlements - --xml "$bundle" 2>/dev/null | python3 -c 'import sys,plistlib; sys.exit(0 if plistlib.loads(sys.stdin.buffer.read()).get("com.apple.security.app-sandbox") is True else 1)'
done
req=$(codesign -dr - "$old" 2>&1 | sed -n 's/^designated => //p')
test -n "$req"
if [[ "$req" == cdhash* ]]; then
    test "${LUMA_FIRST_STABLE_MIGRATION:-0}" == 1 || { echo "Primera migración desde firma ad hoc. Verifica copia y recuperación." >&2; exit 1; }
else
    codesign --verify -R="$req" "$new"
fi
codesign -dr - "$new" 2>&1 | grep -E '^designated => .*certificate'
echo "Identidad verificada. Prueba también el acceso persistente en un sandbox aislado."
