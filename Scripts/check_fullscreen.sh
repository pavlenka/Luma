#!/bin/zsh
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
bench_dir="$(mktemp -d "${TMPDIR%/}/Luma-fullscreen.XXXXXX")"
trap 'rm -rf "$bench_dir"' EXIT
result_dir="${1:-$bench_dir/Fixtures}"
swiftc -O -D LUMA_INTEGRATION -parse-as-library "$project_dir"/Sources/PhotoCore/*.swift \
  "$project_dir"/Sources/App/*.swift \
  "$project_dir/Tests/Integration/FullscreenHarness.swift" -o "$bench_dir/FullscreenHarness"
"$bench_dir/FullscreenHarness" "$result_dir"
