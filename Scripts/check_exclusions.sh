#!/bin/zsh
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
bench_dir="$(mktemp -d "${TMPDIR%/}/Luma-exclusions.XXXXXX")"
trap 'rm -rf "$bench_dir"' EXIT
result_dir="${1:-$bench_dir/Fixtures}"
swiftc -O -D LUMA_INTEGRATION -parse-as-library "$project_dir"/Sources/PhotoCore/*.swift \
  "$project_dir"/Sources/App/*.swift \
  "$project_dir/Tests/Integration/ExclusionHarness.swift" -o "$bench_dir/ExclusionHarness"
"$bench_dir/ExclusionHarness" "$result_dir"
