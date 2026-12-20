#!/bin/bash
set -euo pipefail
dir=${1:?usage: sparkle-tools.sh cache-directory}
mkdir -p "$dir"
dir=$(cd "$dir" && pwd)
version=2.9.6
sha=52bf9e88cdd972fc0c81501377a880e90d47031bd8ca5462488f843e2609e192
archive=${SPARKLE_ARCHIVE:-"$dir/Sparkle-$version.tar.xz"}
if [[ ! -f "$archive" && -z "${SPARKLE_ARCHIVE:-}" ]]; then
  file=$(mktemp "$dir/sparkle.XXXXXXXX")
  trap 'unlink "$file" 2>/dev/null || true' EXIT
  curl -fsSL --retry 3 "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" -o "$file"
  mv "$file" "$archive"
fi
[[ $(shasum -a 256 "$archive" | awk '{print $1}') == "$sha" ]] || { echo "invalid Sparkle $version archive" >&2; exit 1; }
work=$(mktemp -d "$dir/tools.XXXXXXXX")
tar -xJf "$archive" -C "$work"
bin=${SPARKLE_BIN-"$work/bin"}
[[ -n "$bin" && -d "$bin" ]] || { echo "missing Sparkle tools" >&2; exit 1; }
for tool in generate_keys generate_appcast sign_update; do
  [[ -x "$bin/$tool" && ! -L "$bin/$tool" ]] && cmp -s "$bin/$tool" "$work/bin/$tool" || { echo "invalid Sparkle $tool" >&2; exit 1; }
done
echo "$work/bin"
