#!/usr/bin/env bash
# Hash of everything the gate must cover. `--files` prints the file list for
# the pre-commit hook; default prints one aggregate sha256. Adapted from SisuPlayer.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

COVERED_PATHS=(Sources Tests scripts companion .omp/hooks Package.swift Package.resolved project.yml)
EXISTING=()
for path in "${COVERED_PATHS[@]}"; do
  [[ -e "$path" ]] && EXISTING+=("$path")
done

FILES=()
while IFS= read -r -d '' file; do
  [[ -f "$file" ]] && FILES+=("$file")
done < <(git ls-files -co --exclude-standard -z -- "${EXISTING[@]}" | LC_ALL=C sort -z)

if [[ ${#FILES[@]} -eq 0 ]]; then
  echo "source-hash: no covered files found" >&2
  exit 1
fi

if [[ "${1:-}" == "--files" ]]; then
  printf '%s\n' "${FILES[@]}"
  exit 0
fi

for file in "${FILES[@]}"; do
  shasum -a 256 "$file"
done | shasum -a 256 | awk '{print $1}'
