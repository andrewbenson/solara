#!/usr/bin/env bash
set -euo pipefail
unset SOLARA_DATA_DIR SOLARA_UPDATE_FEED_URL

old="${1:?usage: carryover.sh <previous app> <new app>}"
new="${2:?usage: carryover.sh <previous app> <new app>}"
here="$(cd "$(dirname "$0")" && pwd)"
root="$(git -C "$here" rev-parse --show-toplevel)"
test_id="network.benson.solara.carryover"
cdp_old="${CARRYOVER_CDP_PORT:-9394}" cdp_new="$(( ${CARRYOVER_CDP_PORT:-9394} + 1 ))"
pages_port="${CARRYOVER_PAGES_PORT:-8794}"
work="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/ac-carryover.XXXXXX")" && pwd -P)"
server=""
cleanup() {
  pkill -KILL -f "^$work/" 2>/dev/null || true
  [ -n "$server" ] && { kill "$server"; wait "$server"; } 2>/dev/null || true
  defaults delete "$test_id" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$test_id.plist"
  rm -rf "$work"
}
trap cleanup EXIT

copy() {
  ditto "$1" "$2"
  local info="$2/Contents/Info.plist"
  if plutil -extract CrProductDirName raw "$info" >/dev/null 2>&1; then
    "$here/check-installed-data-dir.sh" "$2"
    plutil -replace CrProductDirName -string "$test_id/Chromium" "$info"
  fi
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $test_id" "$info"
  codesign --force --deep --sign - "$2" 2>/dev/null
}
copy "$old" "$work/old/Solara.app"
copy "$new" "$work/new/Solara.app"
swiftc -O "$here/quit.swift" -o "$work/quit" 2>/dev/null
mkdir -p "$work/home" "$work/pages"
ln -s home "$work/aliased-home"
for page in page1 page2 work; do
  printf '<!doctype html><title>Carryover %s</title><h1>%s</h1><form><input name="username" autocomplete="username"><input type="password" autocomplete="current-password"></form>\n' "$page" "$page" > "$work/pages/$page.html"
done
cp -R "$root/packages/solaracore/scripts/fixtures/ext" "$work/extension"
if nc -z -G 2 127.0.0.1 "$pages_port" 2>/dev/null; then
  echo "error: port $pages_port is taken (CARRYOVER_PAGES_PORT)" >&2
  exit 1
fi
python3 -m http.server "$pages_port" --bind 127.0.0.1 --directory "$work/pages" >/dev/null 2>&1 &
server=$!
sleep 1
origin="http://127.0.0.1:$pages_port"
swiftc -O "$here/keys.swift" -o "$work/keys"
swiftc -O "$here/gurl.swift" -o "$work/gurl"
export CARRYOVER_QUIT="$work/quit" CARRYOVER_KEYS="$work/keys" CARRYOVER_GURL="$work/gurl"
timeout 300 node "$here/carryover.mjs" create "$work/old/Solara.app" "$work/home" "$cdp_old" "$origin" "$work/extension" "$work/created.json"
data="$work/aliased-home/Library/Application Support/$test_id"
real_data="$(cd "$data/Chromium" && pwd -P)"
printf 'carryover: data directory %s\ncarryover: data directory realpath %s\n' "$data/Chromium" "$real_data"
if [ "$data/Chromium" = "$real_data" ]; then
  echo 'FAIL  the default data directory must have a different realpath' >&2
  exit 1
fi
timeout 300 node "$here/carryover.mjs" read "$work/new/Solara.app" "$work/aliased-home" "$cdp_new" "$origin" "$work/created.json" "$work/read.json"
ditto "$data" "$work/non-default"
timeout 300 node "$here/carryover.mjs" non-default "$work/new/Solara.app" "$work/aliased-home" "$cdp_new" "$origin" "$work/non-default" "$work/non-default.json"
