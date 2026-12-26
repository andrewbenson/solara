#!/usr/bin/env bash

release_public_ed_key() {
  sed -n 's/^AC_PUBLIC_ED_KEY[[:space:]]*=[[:space:]]*//p' "$root/apps/browser/macos/Identity.xcconfig" | tr -d '\r'
}
release_verify_ad_hoc() {
  local details
  codesign --verify --deep --strict "$1" || return 1
  details="$(codesign -dvv "$1" 2>&1)" || return 1
  grep -qx 'Signature=adhoc' <<<"$details" && ! grep -q '^Authority=' <<<"$details"
}
release_is_unsigned_predecessor() {
  local version
  version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1/Contents/Info.plist")" || return 1
  [[ "$version" =~ ^0\.0\.[0-9]+(-nightly\.[0-9]+)?$ ]] && release_verify_ad_hoc "$1"
}
release_verify_archive() {
  local archive="$1" feed="$2" version="$3" public_key="$4" verifier="$5" expected_build="${6:-}" metadata signature length
  [ -n "$public_key" ] && [ -s "$archive" ] || return 1
  metadata="$(python3 -I - "$feed" "$version" "$expected_build" <<'PY'
import sys, xml.etree.ElementTree as ET
path, version, expected_build = sys.argv[1:]
ns = {"s": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
items = [i for i in ET.parse(path).getroot().findall("./channel/item") if i.findtext("s:shortVersionString", namespaces=ns) == version]
if len(items) != 1:
    sys.exit("error: appcast must have exactly one matching version")
if expected_build and items[0].findtext("s:version", namespaces=ns) != expected_build:
    sys.exit("error: appcast build differs from the supplied app")
enclosures = items[0].findall("enclosure")
if len(enclosures) != 1:
    sys.exit("error: appcast must have exactly one enclosure")
enclosure = enclosures[0]
signature = enclosure.get("{" + ns["s"] + "}edSignature", "")
length = enclosure.get("length", "")
if not signature or not length.isdigit():
    sys.exit("error: appcast enclosure has no EdDSA signature or length")
print(signature)
print(length)
PY
)" || return 1
  signature="$(sed -n '1p' <<<"$metadata")"
  length="$(sed -n '2p' <<<"$metadata")"
  [ "$length" = "$(stat -f %z "$archive")" ] && "$verifier" verify "$archive" "$signature" "$public_key"
}
release_select_test_identity() {
  identity="${UPDATE_TEST_IDENTITY:-}"
  test_keychain=""
  if [ -z "$identity" ]; then
    identity="$(security find-identity -v -p codesigning | awk '/"Apple Development/ && !/CSSMERR_|REVOKED|EXPIRED/ && !found++ { print $2 }')"
  fi
  if [ -n "$identity" ] && [ "$identity" != "Workhorse Test Signing" ]; then return 0; fi
  test_keychain="$HOME/Library/Keychains/workhorse-test-signing.keychain-db"
  [ -f "$test_keychain" ] || return 1
  security unlock-keychain -p workhorse-test-signing "$test_keychain" 2>/dev/null || return 1
  identity="$(security find-identity -v -p codesigning "$test_keychain" | awk '/"Workhorse Test Signing"/ && !/CSSMERR_|REVOKED|EXPIRED/ && !found++ { print $2 }')"
  [ -n "$identity" ]
}
release_sign_test_copy() {
  local keychain="${2:-}"
  if [ "${SOLARA_RELEASE_UNSIGNED:-0}" = 1 ]; then
    codesign --force --timestamp=none --sign - --preserve-metadata=identifier,entitlements,flags,runtime "$1" \
      && release_verify_ad_hoc "$1"
  else
    codesign --force --deep --timestamp=none --sign "$identity" ${keychain:+--keychain "$keychain"} --preserve-metadata=identifier,entitlements,flags,runtime "$1" \
      && codesign --verify --deep --strict "$1"
  fi
}

release_verify_feed() {
  if [ "${2:-}" = published ] && [ "${SOLARA_BOOTSTRAP_FEED:-0}" = 1 ] &&
      [ "$(shasum -a 256 "$1" | awk '{print $1}')" = 8da5ba778475fcbdef350bdf2c6400702d45e60976cb665bc4f375d241fc243b ]; then
    echo "Bootstrap: exact unsigned 0.5.1 feed through build 155" >&2
    return 0
  fi
  swift "$root/.claude/skills/release/scripts/ed25519.swift" verify-feed "$1" "$(release_public_ed_key)"
}

release_sign_feed() (
  set -euo pipefail
  local scratch tools account
  scratch="$(mktemp -d "$(dirname "$1")/.sign-feed.XXXXXX")"
  trap 'rm -rf "$scratch"' EXIT
  tools="${2:-}"
  if [ -z "$tools" ]; then
    tools=$("$root/scripts/lib/sparkle-tools.sh" "$scratch")
  fi
  if [ -n "${SPARKLE_KEY_FILE:-}" ]; then
    [ -s "$SPARKLE_KEY_FILE" ] || { echo "Missing SPARKLE_KEY_FILE" >&2; exit 1; }
    args=(--ed-key-file "$SPARKLE_KEY_FILE")
  else
    account="${SPARKLE_ACCOUNT:-$(ac_identity AC_SPARKLE_ACCOUNT)}"
    [ -n "$account" ] || { echo "Missing Sparkle account" >&2; exit 1; }
    (umask 077; "$tools/generate_keys" --account "$account" -x "$scratch/key" >/dev/null 2>&1) || { echo "Could not export the Sparkle key" >&2; exit 1; }
    args=(--ed-key-file "$scratch/key")
  fi
  cp "$1" "$scratch/appcast.xml"
  "$tools/sign_update" -p "${args[@]}" "$scratch/appcast.xml" 2>/dev/null || { echo "Feed signing failed" >&2; exit 1; }
  release_verify_feed "$scratch/appcast.xml" || exit 1
  python3 -I -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$scratch/appcast.xml" || exit 1
  mv "$scratch/appcast.xml" "$1"
)
