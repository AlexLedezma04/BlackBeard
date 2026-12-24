#!/usr/bin/env bash
# Downloads the sources in sources.txt once into .cache/src/, checks their
# hashes and prints their paths.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
src="$(cd "$here/../.." && pwd)/.cache/src"
mkdir -p "$src"

while read -r name _ url sha; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  file="$src/$(basename "$url")"
  if [[ ! -f "$file" ]]; then curl -sSfL -o "$file.part" "$url" && mv "$file.part" "$file"; fi
  echo "$sha  $file" | sha256sum -c --quiet - || { echo "bad hash: $file" >&2; exit 1; }
  echo "$file"
done < "$here/sources.txt"
