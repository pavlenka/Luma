#!/bin/zsh
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
bench_dir="$(mktemp -d "${TMPDIR%/}/Luma-trash.XXXXXX")"
trap 'rm -rf "$bench_dir"' EXIT
swiftc -O -D LUMA_INTEGRATION -parse-as-library "$project_dir"/Sources/PhotoCore/*.swift \
  "$project_dir"/Sources/App/*.swift \
  "$project_dir/Tests/Integration/TrashHarness.swift" -o "$bench_dir/TrashHarness"
"$bench_dir/TrashHarness" "$bench_dir/Fixtures"
