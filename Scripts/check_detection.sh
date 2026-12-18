#!/bin/zsh
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
bench_dir="$(mktemp -d "${TMPDIR%/}/Luma-detection.XXXXXX")"
trap 'rm -rf "$bench_dir"' EXIT
swiftc -O -parse-as-library "$project_dir"/Sources/PhotoCore/*.swift \
  "$project_dir/Sources/App/LibraryModel.swift" \
  "$project_dir/Sources/App/ImagePipeline.swift" \
  "$project_dir/Sources/App/PhotoCollection.swift" \
  "$project_dir/Tests/Integration/DetectionHarness.swift" -o "$bench_dir/DetectionHarness"
log_file="${LUMA_DETECTION_LOG:-$bench_dir/Detection.log}"
echo "Verificando detección con 50.000 fotos y 10.000 carpetas…"
if ! LUMA_MEASURE_DETECTION=1 "$bench_dir/DetectionHarness" "$bench_dir/Fixtures" > "$log_file" 2>&1; then
  tail -40 "$log_file"
  exit 1
fi
python3 "$project_dir/Scripts/summarize_detection.py" "$log_file"
