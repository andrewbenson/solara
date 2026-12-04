#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
src=${CHROMIUM_SRC:-$HOME/chromium-build/chromium_git/chromium/src}
owned=(chrome/browser/solara)

replaced() {
  local prune=() dir
  for dir in "${owned[@]}"; do prune+=(-path "./$dir" -prune -o); done
  (cd "$here/src" && find . "${prune[@]}" -type f ! -name '.*' -print | sed 's|^\./||' | sort)
}
if [[ "${1:-}" == --paths ]]; then
  replaced
  printf '%s\n' components/history/core/browser/history_database.h
  exit 0
fi

history_patch="$here/history-page-task.patch"
[[ -f "$src/components/history/core/browser/history_database.h" ]]
if ! (cd "$src" && git apply --check --reverse "$history_patch" 2>/dev/null); then
  if [[ "${1:-}" == --check ]]; then
    echo "drift: components/history/core/browser/history_database.h" >&2
    exit 1
  fi
  (cd "$src" && git apply "$history_patch")
fi

for dir in "${owned[@]}"; do
  if [[ "${1:-}" == --check ]]; then
    diff -r "$here/src/$dir" "$src/$dir" >/dev/null || { echo "drift: $dir" >&2; exit 1; }
  else
    mkdir -p "$src/$dir"
    rsync -rlp --delete --checksum "$here/src/$dir/" "$src/$dir/"
  fi
done

while IFS= read -r path; do
  [[ -f "$src/$path" ]] || { echo "error: $path isn't in the tree: src/ replaces Chromium's files, it adds none" >&2; exit 1; }
  from="$here/src/$path"
  if [[ "${1:-}" == --check ]]; then
    cmp -s "$from" "$src/$path" || { echo "drift: $path" >&2; exit 1; }
  else
    cmp -s "$from" "$src/$path" || cp "$from" "$src/$path"
  fi
done < <(replaced)
