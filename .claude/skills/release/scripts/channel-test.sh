#!/usr/bin/env bash
set -euo pipefail

old="${1:?usage: channel-test.sh <installed app> [new app]}"
new="${2:-$old}"
here="$(cd "$(dirname "$0")" && pwd)"
root="$(git -C "$here" rev-parse --show-toplevel)"
. "$here/verify-release.sh"
test_id="network.benson.solara.channeltest"
port="${CHANNEL_TEST_PORT:-8797}"
work="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/ac-channel-test.XXXXXX")" && pwd -P)"
server=""
status=0
cleanup() {
  [ -n "$server" ] && { kill "$server"; wait "$server"; } 2>/dev/null || true
  defaults delete "$test_id" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$test_id.plist"
  rm -rf "$work"
}
trap cleanup EXIT
check() {
  if [ "$2" = 1 ]; then echo "PASS  $1"; else echo "FAIL  $1"; status=1; fi
}
plist() { /usr/libexec/PlistBuddy "$@"; }
info() { plist -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }

if nc -z -G 2 127.0.0.1 "$port" 2>/dev/null; then
  echo "error: port $port is taken (CHANNEL_TEST_PORT)" >&2
  exit 1
fi
tools=$("$root/scripts/lib/sparkle-tools.sh" "$work/tools")
swiftc -O "$here/ed25519.swift" -o "$work/ed25519" 2>/dev/null
public_key="$("$work/ed25519" generate "$work/key")"
if [ "${SOLARA_RELEASE_UNSIGNED:-0}" = 1 ]; then
  release_verify_ad_hoc "$old" && release_verify_ad_hoc "$new" || { echo "error: unsigned inputs must have valid ad hoc signatures" >&2; exit 1; }
  trusted_key="$(release_public_ed_key)"
  [ "$(info "$old" SUPublicEDKey)" = "$trusted_key" ] && [ "$(info "$new" SUPublicEDKey)" = "$trusted_key" ] \
    || { echo "error: unsigned inputs must trust AC_PUBLIC_ED_KEY" >&2; exit 1; }
  source_version="$(info "$new" CFBundleShortVersionString)"
  source_dist="$(dirname "$(dirname "$new")")"
  source_archive="${CHANNEL_TEST_ARCHIVE:-$source_dist/$(info "$new" CFBundleName)-$source_version.zip}"
  source_appcast="${CHANNEL_TEST_APPCAST:-$source_dist/appcast.xml}"
  release_verify_archive "$source_archive" "$source_appcast" "$source_version" "$trusted_key" "$work/ed25519" "$(info "$new" CFBundleVersion)" \
    || { echo "error: input archive EdDSA signature does not match AC_PUBLIC_ED_KEY (CHANNEL_TEST_ARCHIVE, CHANNEL_TEST_APPCAST)" >&2; exit 1; }
  identity=-
else
  release_select_test_identity || { echo "error: no usable test signing identity" >&2; exit 1; }
fi
ditto "$old/Contents/Frameworks/Sparkle.framework" "$work/fw/Sparkle.framework"
codesign --force --deep --timestamp=none --sign "$identity" ${test_keychain:+--keychain "$test_keychain"} "$work/fw/Sparkle.framework" 2>/dev/null
frameworks="$work/fw"
if [ ! -d "$frameworks/Sparkle.framework/Modules" ] || [ ! -d "$frameworks/Sparkle.framework/Headers" ]; then
  frameworks="${SPARKLE_FRAMEWORK_DIR:?set SPARKLE_FRAMEWORK_DIR to matching Sparkle development frameworks for a stripped archive}"
  for key in CFBundleVersion CFBundleShortVersionString; do
    [ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$frameworks/Sparkle.framework/Resources/Info.plist")" = "$(/usr/libexec/PlistBuddy -c "Print :$key" "$work/fw/Sparkle.framework/Resources/Info.plist")" ] || { echo "Sparkle $key does not match the old app" >&2; exit 1; }
  done
fi
swiftc -O "$here/sparkle-host.swift" -F "$frameworks" -framework Sparkle -Xlinker -rpath -Xlinker "$work/fw" \
  -o "$work/sparkle-host" 2>"$work/swiftc.log" || { cat "$work/swiftc.log" >&2; exit 1; }
swiftc -O "$here/version-order.swift" -F "$frameworks" -framework Sparkle -Xlinker -rpath -Xlinker "$work/fw" \
  -o "$work/version-order" 2>"$work/swiftc.log" || { cat "$work/swiftc.log" >&2; exit 1; }
codesign --force --timestamp=none --sign "$identity" ${test_keychain:+--keychain "$test_keychain"} "$work/sparkle-host" "$work/version-order" 2>/dev/null

from="$(info "$old" CFBundleShortVersionString)" build="$(info "$old" CFBundleVersion)"
case "$from" in *-nightly.*) echo "error: start from a stable build ($old is $from)" >&2; exit 1 ;; esac
next="$(awk -F. '{ printf "%d.%d.%d", $1, $2, $3 + 1 }' <<<"$from")"
after="$(awk -F. '{ printf "%d.%d.%d", $1, $2, $3 + 2 }' <<<"$from")"
nightly1="$next-nightly.1" stable="$next" nightly2="$after-nightly.1"

"$work/version-order" "$from=$build" "$nightly1=$((build + 1))" "$next-nightly.2=$((build + 2))" "$stable=$((build + 3))" \
  "$nightly2=$((build + 4))" > "$work/order.log" && ok=1 || ok=0
cat "$work/order.log"
check "Sparkle's comparator orders the builds $from < $nightly1 < $next-nightly.2 < $stable < $nightly2" $ok
"$work/version-order" "$nightly1=$nightly1" "$next-nightly.2=$next-nightly.2" >/dev/null 2>&1 && ok=0 || ok=1
check "the short versions alone don't order nightlies ($nightly1 vs $next-nightly.2), so sparkle:version stays the build number" $ok

zip_name="$(basename "$new")"
installed_name="$(basename "$old")"
mkdir -p "$work/installed" "$work/home"
ditto "$old" "$work/installed/$installed_name"
plist -c "Set :CFBundleIdentifier $test_id" -c "Set :SUPublicEDKey $public_key" "$work/installed/$installed_name/Contents/Info.plist"
release_sign_test_copy "$work/installed/$installed_name" "${test_keychain:-}"

candidate() {
  local short="$1" number="$2" channel="$3" dir="$work/candidates/$1"
  mkdir -p "$dir"
  ditto "$new" "$dir/$zip_name"
  local info_plist="$dir/$zip_name/Contents/Info.plist"
  plist -c "Set :CFBundleIdentifier $test_id" -c "Set :SUPublicEDKey $public_key" \
    -c "Set :CFBundleShortVersionString $short" -c "Set :CFBundleVersion $number" "$info_plist"
  plist -c "Delete :ACUpdateChannel" "$info_plist" >/dev/null 2>&1 || true
  [ "$channel" = stable ] || plist -c "Add :ACUpdateChannel string $channel" "$info_plist"
  release_sign_test_copy "$dir/$zip_name" "${test_keychain:-}"
  (cd "$dir" && ditto -c -k --keepParent "$zip_name" "$work/candidates/Solara-$short.zip")
  rm -rf "$dir"
}
candidate "$nightly1" $((build + 1)) nightly
candidate "$stable" $((build + 3)) stable
candidate "$nightly2" $((build + 4)) nightly

publish() {
  local feed="$work/feeds/$1" short channel_args
  shift
  mkdir -p "$feed/archives"
  for short in "$@"; do
    channel_args=()
    case "$short" in *-nightly.*) channel_args=(--channel nightly) ;; esac
    cp -c "$work/candidates/Solara-$short.zip" "$feed/archives/"
    "$tools/generate_appcast" --ed-key-file "$work/key" ${channel_args[@]+"${channel_args[@]}"} \
      --download-url-prefix "http://127.0.0.1:$port/$(basename "$feed")/" "$feed/archives" > "$feed/generate.log" 2>&1 \
      || { cat "$feed/generate.log" >&2; exit 1; }
    mv "$feed/archives/Solara-$short.zip" "$feed/"
    rm -rf "$feed/archives/old_updates"
  done
  "$tools/sign_update" -p --ed-key-file "$work/key" "$feed/archives/appcast.xml"
  "$work/ed25519" verify-feed "$feed/archives/appcast.xml" "$public_key"
  mv "$feed/archives/appcast.xml" "$feed/appcast.xml"
  for short in "$@"; do
    release_verify_archive "$feed/Solara-$short.zip" "$feed/appcast.xml" "$short" "$public_key" "$work/ed25519" \
      || { echo "error: channel fixture archive EdDSA signature is invalid" >&2; exit 1; }
  done
  rm -rf "$feed/archives"
}
publish nightly-only "$nightly1"
publish nightly-then-stable "$nightly1" "$stable"
publish all "$nightly1" "$stable" "$nightly2"
grep -c '<sparkle:channel>nightly</sparkle:channel>' "$work/feeds/all/appcast.xml" | grep -qx 2 && ok=1 || ok=0
check "generate_appcast --channel nightly tags the nightly items and leaves the stable one untagged" $ok

python3 -m http.server "$port" --bind 127.0.0.1 --directory "$work/feeds" >/dev/null 2>&1 &
server=$!
sleep 1

scenario() {
  local what="$1" feed="$2" expected="$3" channels="${4:-}" copy="$work/run/$2-${4:-stable}"
  rm -rf "$copy" && mkdir -p "$copy"
  cp -cR "$work/installed/$installed_name" "$copy/"
  defaults delete "$test_id" >/dev/null 2>&1 || true
  if HOME="$work/home" CFFIXED_USER_HOME="$work/home" timeout 300 "$work/sparkle-host" "$copy/$installed_name" \
    "http://127.0.0.1:$port/$feed/appcast.xml" "$expected" $channels > "$copy.log" 2>&1; then
    if [ "$expected" = none ] || [ "$(info "$copy/$installed_name" CFBundleShortVersionString)" = "$expected" ]; then
      codesign --verify --deep --strict "$copy/$installed_name" && ok=1 || ok=0
      if [ "${SOLARA_RELEASE_UNSIGNED:-0}" = 1 ]; then release_verify_ad_hoc "$copy/$installed_name" || ok=0; fi
    else ok=0; fi
  else
    ok=0
  fi
  [ "$ok" = 1 ] || sed 's/^/      /' "$copy.log"
  check "$what" $ok
  rm -rf "$copy"
}
scenario "$from on stable (every shipped build) isn't offered $nightly1" nightly-only none
scenario "$from on nightly gets $nightly1" nightly-only "$nightly1" nightly
scenario "$from on nightly gets $stable when it's the newest" nightly-then-stable "$stable" nightly
scenario "$from on stable gets $stable and skips the newer $nightly2" all "$stable"
scenario "$from on nightly gets the newest of both, $nightly2" all "$nightly2" nightly
exit $status
