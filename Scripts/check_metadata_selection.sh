#!/bin/zsh
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
bench_dir="$(mktemp -d "${TMPDIR%/}/Luma-metadata-selection.XXXXXX")"
trap 'rm -rf "$bench_dir"' EXIT
swiftc -O -D LUMA_INTEGRATION -parse-as-library "$project_dir"/Sources/PhotoCore/*.swift \
  "$project_dir"/Sources/App/*.swift \
  "$project_dir/Tests/Integration/MetadataSelectionHarness.swift" -o "$bench_dir/MetadataSelectionHarness"
"$bench_dir/MetadataSelectionHarness" "${1:-$bench_dir/Fixtures}"
