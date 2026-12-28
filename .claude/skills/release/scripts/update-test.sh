#!/usr/bin/env bash
set -euo pipefail

old="${1:?usage: update-test.sh <previous app> <new app> <appcast.xml> <version>}"
new="${2:?}" appcast="${3:?}" version="${4:?}"
here="$(cd "$(dirname "$0")" && pwd)"
root="$(git -C "$here" rev-parse --show-toplevel)"
. "$here/verify-release.sh"
test_id="network.benson.solara.updatetest"
[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$old/Contents/Info.plist")" = \
  "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$new/Contents/Info.plist")" ] || { echo "error: update test requires the same bundle id" >&2; exit 1; }
port="${UPDATE_TEST_PORT:-8796}"
work="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/ac-update-test.XXXXXX")" && pwd -P)"
server=""
cleanup() {
  [ -n "$server" ] && { kill "$server"; wait "$server"; } 2>/dev/null || true
  defaults delete "$test_id" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$test_id.plist"
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL  Sparkle updates the previous build in place  ($*)"; exit 1; }
plist() { /usr/libexec/PlistBuddy "$@"; }

swiftc -O "$here/ed25519.swift" -o "$work/ed25519" 2>/dev/null
public_key="$("$work/ed25519" generate "$work/key")"
migration=0
test_keychain=""
release_is_unsigned_predecessor "$old" && migration=1
if [ "${SOLARA_RELEASE_UNSIGNED:-0}" = 1 ]; then
  release_verify_ad_hoc "$old" && release_verify_ad_hoc "$new" || fail "unsigned inputs must have valid ad hoc signatures"
  identity=-
else
  if [ "$migration" = 1 ]; then
    codesign --verify --deep --strict "$new" \
      && grep -q '^Authority=Developer ID Application:' <<<"$(codesign -dvv "$new" 2>&1)" \
      || fail "the 0.0.x migration target must have a valid Developer ID signature"
  fi
  release_select_test_identity || fail "no usable Apple Development or Workhorse Test Signing identity to sign the test copies with"
fi
if [ "${SOLARA_RELEASE_UNSIGNED:-0}" = 1 ] || [ "$migration" = 1 ]; then
  archive="$(dirname "$appcast")/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$new/Contents/Info.plist")-$version.zip"
  trusted_key="$(release_public_ed_key)"
  [ "$(plist -c 'Print :SUPublicEDKey' "$new/Contents/Info.plist")" = "$trusted_key" ] \
    && [ "$(plist -c 'Print :SUPublicEDKey' "$old/Contents/Info.plist")" = "$trusted_key" ] \
    && release_verify_archive "$archive" "$appcast" "$version" "$trusted_key" "$work/ed25519" "$(plist -c 'Print :CFBundleVersion' "$new/Contents/Info.plist")" \
    || fail "release archive EdDSA signature does not match AC_PUBLIC_ED_KEY"
fi
retag() {
  plist -c "Set :CFBundleIdentifier $2" -c "Set :SUPublicEDKey $public_key" "$1/Contents/Info.plist"
  if [ "$migration" = 1 ] && [ "$1" = "$work/installed/$installed_name" ]; then
    SOLARA_RELEASE_UNSIGNED=1 release_sign_test_copy "$1"
  else
    release_sign_test_copy "$1" "$test_keychain"
  fi
}
installed_name="$(basename "$old")"
zip_name="$(basename "$new")"
mkdir -p "$work/installed" "$work/new" "$work/feed" "$work/home"
ditto "$old" "$work/installed/$installed_name"
ditto "$new" "$work/new/$zip_name"
retag "$work/installed/$installed_name" "$test_id"
retag "$work/new/$zip_name" "$test_id"
ditto "$old/Contents/Frameworks/Sparkle.framework" "$work/fw/Sparkle.framework"
codesign --force --deep --timestamp=none --sign "$identity" ${test_keychain:+--keychain "$test_keychain"} "$work/fw/Sparkle.framework" 2>/dev/null
frameworks="$work/fw"
if [ ! -d "$frameworks/Sparkle.framework/Modules" ] || [ ! -d "$frameworks/Sparkle.framework/Headers" ]; then
  frameworks="${SPARKLE_FRAMEWORK_DIR:?set SPARKLE_FRAMEWORK_DIR to matching Sparkle development frameworks for a stripped archive}"
  for key in CFBundleVersion CFBundleShortVersionString; do
    [ "$(plist -c "Print :$key" "$frameworks/Sparkle.framework/Resources/Info.plist")" = "$(plist -c "Print :$key" "$work/fw/Sparkle.framework/Resources/Info.plist")" ] || fail "Sparkle $key does not match the old app"
  done
fi
swiftc -O "$here/sparkle-host.swift" -F "$frameworks" -framework Sparkle -Xlinker -rpath -Xlinker "$work/fw" \
  -o "$work/sparkle-host" 2>"$work/swiftc.log" || { cat "$work/swiftc.log" >&2; exit 1; }
codesign --force --timestamp=none --sign "$identity" ${test_keychain:+--keychain "$test_keychain"} "$work/sparkle-host" 2>/dev/null

zip="$work/feed/Solara-$version.zip"
ditto -c -k --keepParent "$work/new/$zip_name" "$zip"
signature="$("$work/ed25519" sign "$zip" "$work/key")"
"$work/ed25519" verify "$zip" "$signature" "$public_key" || fail "test archive EdDSA signature is invalid"
python3 - "$appcast" "$version" "http://127.0.0.1:$port/$(basename "$zip")" "$(stat -f %z "$zip")" "$signature" > "$work/feed/appcast.xml" <<'PY'
import re, sys
source, version, url, length, signature = sys.argv[1:]
xml = open(source).read()
items = [i for i in re.findall(r"<item>.*?</item>", xml, re.S) if f"<sparkle:shortVersionString>{version}<" in i]
if not items: sys.exit(f"no {version} item in {source}")
item = re.sub(r'url="[^"]*"', f'url="{url}"', items[0])
item = re.sub(r'length="[^"]*"', f'length="{length}"', item)
item = re.sub(r'sparkle:edSignature="[^"]*"', f'sparkle:edSignature="{signature}"', item)
item = re.sub(r"\s*<sparkle:phasedRolloutInterval>.*?</sparkle:phasedRolloutInterval>", "", item)
print(xml[: xml.index("<item>")] + item + "\n    </channel>\n</rss>")
PY
tools=$("$root/scripts/lib/sparkle-tools.sh" "$work/tools")
cp "$work/feed/appcast.xml" "$work/feed/unsigned.xml"
"$tools/sign_update" -p --disable-signing-warning --ed-key-file "$work/key" "$work/feed/appcast.xml"
"$work/ed25519" verify-feed "$work/feed/appcast.xml" "$public_key"
if nc -z -G 2 127.0.0.1 "$port" 2>/dev/null; then
  echo "error: port $port is taken (UPDATE_TEST_PORT)" >&2
  exit 1
fi
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$work/feed" >/dev/null 2>&1 &
server=$!
sleep 1

installed="$work/installed/$installed_name"
from="$(plist -c "Print :CFBundleShortVersionString" "$installed/Contents/Info.plist")"
channel="$(sed -n 's/.*<sparkle:channel>\([^<]*\)<.*/\1/p' "$work/feed/appcast.xml" | head -1)"
if [ "$(plist -c 'Print :SURequireSignedFeed' "$installed/Contents/Info.plist" 2>/dev/null || true)" = true ]; then
  sed 's|</channel>| </channel>|' "$work/feed/appcast.xml" > "$work/feed/changed.xml"
  "$work/ed25519" generate "$work/other-key" > "$work/other-public"
  cp "$work/feed/appcast.xml" "$work/feed/other.xml"
  "$tools/sign_update" -p --disable-signing-warning --ed-key-file "$work/other-key" "$work/feed/other.xml"
  "$work/ed25519" verify-feed "$work/feed/other.xml" "$(cat "$work/other-public")"
  head -c "$(( $(stat -f %z "$work/feed/appcast.xml") - 20 ))" "$work/feed/appcast.xml" > "$work/feed/truncated.xml"
  printf '%s\n' '<html><body>Service unavailable</body></html>' > "$work/feed/error.xml"
  for bad in unsigned changed other truncated error; do
    if HOME="$work/home" CFFIXED_USER_HOME="$work/home" timeout 60 "$work/sparkle-host" "$installed" \
        "http://127.0.0.1:$port/$bad.xml" "$version" $channel > "$work/$bad.log" 2>&1; then
      fail "accepted $bad feed"
    fi
    cat "$work/$bad.log"
    grep -q 'Code=1000' "$work/$bad.log" && grep -q 'Code=3002' "$work/$bad.log" \
      && ! grep -q 'sparkle: found' "$work/$bad.log" || fail "expected feed validation error for $bad"
    echo "PASS  rejected $bad feed before download"
  done
fi
if [ -n "$channel" ]; then
  HOME="$work/home" CFFIXED_USER_HOME="$work/home" timeout 300 "$work/sparkle-host" "$installed" \
    "http://127.0.0.1:$port/appcast.xml" none > "$work/sparkle-default.log" 2>&1 \
    || { sed 's/^/      /' "$work/sparkle-default.log"; echo "FAIL  a copy of $from on the stable channel ignores $version ($channel)"; exit 1; }
  sed 's/^/      /' "$work/sparkle-default.log"
  echo "PASS  a copy of $from on the stable channel ignores $version ($channel)"
fi
HOME="$work/home" CFFIXED_USER_HOME="$work/home" timeout 300 "$work/sparkle-host" "$installed" \
  "http://127.0.0.1:$port/appcast.xml" "$version" $channel > "$work/sparkle.log" 2>&1 \
  || { sed 's/^/      /' "$work/sparkle.log"; fail "Sparkle didn't install it"; }
sed 's/^/      /' "$work/sparkle.log"
codesign --verify --deep --strict "$installed" 2>/dev/null || fail "the installed bundle isn't sealed"
[ "${SOLARA_RELEASE_UNSIGNED:-0}" != 1 ] || release_verify_ad_hoc "$installed" || fail "the installed bundle is not valid ad hoc code"
mtree -c -k type,mode,link,size,sha256digest -p "$work/new/$zip_name" > "$work/new.mtree"
differences="$(mtree -p "$installed" -f "$work/new.mtree" 2>&1 | head -5 || true)"
[ -z "$differences" ] || fail "the installed bundle differs from the new build: $differences"
ls "$work/installed" | grep -qvxF "$installed_name" && fail "left beside it: $(ls "$work/installed" | tr '\n' ' ')"
echo "PASS  Sparkle on $from${channel:+ on the $channel channel} updates a copy in place to $version (feed, EdDSA, extraction, installer; the bundle is the new build's, sealed)"
