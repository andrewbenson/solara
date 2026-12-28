#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
export root="$(cd "$here/../../../.." && pwd)" publish="$here/publish.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/publish-test.XXXXXX")"
export scratch
trap 'rm -rf "$scratch"' EXIT
export PATH="$scratch:$PATH" RELEASE_DIST="$scratch" TMPDIR="$scratch"
unset PUBLISH_LOCK SOLARA_RELEASE_UNSIGNED
touch "$scratch"/{Solara-1.2.3.dmg,Solara-1.2.3.zip,solara-cli-1.2.3-macos-arm64.tar.gz{,.sha256},release-notes.md}
mkdir -p "$scratch/apps/browser/macos" "$scratch/export/Solara.app/Contents"
ln -s "$root/scripts" "$scratch/scripts"
ln -s "$root/.claude" "$scratch/.claude"
export SPARKLE_KEY_FILE="$scratch/key"
swiftc "$here/ed25519.swift" -o "$scratch/ed25519"
public="$("$scratch/ed25519" generate "$SPARKLE_KEY_FILE")"
echo "AC_PUBLIC_ED_KEY = $public" > "$scratch/apps/browser/macos/Identity.xcconfig"
info="$scratch/export/Solara.app/Contents/Info.plist"
plutil -create xml1 "$info"
plutil -insert SUPublicEDKey -string "$public" "$info"
plutil -insert CFBundleVersion -string 9 "$info"
plutil -insert CFBundleShortVersionString -string 1.2.3 "$info"
printf zip > "$scratch/Solara-1.2.3.zip"
printf dmg > "$scratch/Solara-1.2.3.dmg"
"$scratch/ed25519" sign "$scratch/Solara-1.2.3.dmg" "$SPARKLE_KEY_FILE" > "$scratch/Solara-1.2.3.dmg.edSignature"
signature="$("$scratch/ed25519" sign "$scratch/Solara-1.2.3.zip" "$SPARKLE_KEY_FILE")"
cat > "$scratch/appcast.xml" <<XML
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel>
<item><sparkle:shortVersionString>1.2.3</sparkle:shortVersionString><sparkle:version>9</sparkle:version><enclosure length="3" sparkle:edSignature="$signature" url="https://example.org/test.zip"/></item>
</channel>
</rss>
XML
. "$here/verify-release.sh"
tools=$("$root/scripts/lib/sparkle-tools.sh" "$scratch/tools")
export SPARKLE_ARCHIVE="${SPARKLE_ARCHIVE:-$scratch/tools/Sparkle-2.9.6.tar.xz}"
root="$scratch" release_sign_feed "$scratch/appcast.xml" "$tools"
cat > "$scratch/xcodebuild" <<'SH'
#!/bin/bash
printf '%s\n' 'AC_RELEASE_REPO = fixture/fixture' 'AC_PRODUCT_NAME = Solara' 'AC_NOTES_URL = fixture'
SH
cat > "$scratch/git" <<'SH'
#!/bin/bash
set -eu
case " $* " in
  *" rev-parse "*) echo "$scratch" ;;
  *" ls-remote "*" --tags "*) exit 0 ;;
  *" hash-object "*) echo tree ;;
  *" commit-tree "*) echo "commit-$PPID" ;;
  *" push "*)
    echo push >> "$scratch/actions"
    if [[ "${!#}" == :refs/heads/release-lock ]]; then
      [[ "$*" == *"--force-with-lease=refs/heads/release-lock:$(cat "$scratch/ref") "* ]]
      rm "$scratch/ref"
    else
      [[ "$*" == *"--force-with-lease=refs/heads/release-lock: "* ]]
      set -C
      refspec="${!#}"
      echo "${refspec%%:*}" > "$scratch/ref"
    fi ;;
  *" ls-remote "*) cat "$scratch/ref" ;;
  *" fetch "*) exit 0 ;;
  *" cat-file "*) printf '\npublish lock: fixture by tester since %s\n' "$(date +%s)" ;;
  *) exit 99 ;;
esac
SH
cat > "$scratch/gh" <<'SH'
#!/bin/bash
set -eu
case "$1 $2" in
  "release view"|"release list") exit 0 ;;
  "repo view") exit 1 ;;
  "release create")
    test -f "$scratch/ref"
    test -z "${NESTED:-}"
    if NESTED=1 bash "$publish" 1.2.3 > "$scratch/second" 2>&1; then exit 1; fi
    grep -q 'publishing is locked by' "$scratch/second"
    test -f "$scratch/ref"
    for asset in "$@"; do
      if [[ "$asset" = */appcast.xml ]]; then
        test "$asset" != "$scratch/appcast.xml"
        cmp "$scratch/appcast.xml" "$asset"
        echo verified > "$scratch/snapshot"
      fi
    done
    echo create >> "$scratch/actions"
    test -z "${FAIL_CREATE:-}" ;;
  *) exit 99 ;;
esac
SH
cat > "$scratch/curl" <<'SH'
#!/bin/bash
cat "$scratch/appcast.xml"
SH
chmod +x "$scratch"/{git,gh,curl,xcodebuild}
bash "$publish" 1.2.3 --dry-run
test ! -e "$scratch/ref"
test ! -e "$scratch/actions"
bash "$publish" 1.2.3
test ! -e "$scratch/ref"
test -s "$scratch/snapshot"
test "$(cat "$scratch/actions")" = $'push\npush\ncreate\npush'
if FAIL_CREATE=1 bash "$publish" 1.2.3; then exit 1; fi
test ! -e "$scratch/ref"
test "$(grep -c create "$scratch/actions")" = 2
echo occupied > "$scratch/ref"
cp "$scratch/actions" "$scratch/before"
bash "$publish" 1.2.3 --dry-run --break-lock
cmp "$scratch/before" "$scratch/actions"
test "$(cat "$scratch/ref")" = occupied

for asset in Solara-1.2.3.zip Solara-1.2.3.dmg appcast.xml; do
  cp "$scratch/$asset" "$scratch/original"
  if [ "$asset" = appcast.xml ]; then printf bad >> "$scratch/$asset"; else printf bad > "$scratch/$asset"; fi
  if bash "$publish" 1.2.3 --dry-run > "$scratch/rejected" 2>&1; then exit 1; fi
  grep -Eq 'EdDSA signature|Sparkle feed signature' "$scratch/rejected" || { cat "$scratch/rejected"; exit 1; }
  mv "$scratch/original" "$scratch/$asset"
done
cmp "$scratch/before" "$scratch/actions"
echo "PASS  Developer ID publish rejects modified ZIP, DMG and feed before upload"

root="$scratch"
cat > "$scratch/live.xml" <<XML
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel>
<item><sparkle:shortVersionString>1.2.2</sparkle:shortVersionString><sparkle:version>8</sparkle:version><sparkle:phasedRolloutInterval>86400</sparkle:phasedRolloutInterval></item>
</channel>
</rss>
XML
cp "$scratch/live.xml" "$scratch/unsigned.xml"
release_sign_feed "$scratch/live.xml"
sed 's/86400/86401/' "$scratch/live.xml" > "$scratch/changed.xml"
"$scratch/ed25519" generate "$scratch/other" > "$scratch/other.pub"
cp "$scratch/live.xml" "$scratch/other.xml"
"$tools/sign_update" -p --ed-key-file "$scratch/other" "$scratch/other.xml"
for feed in unsigned changed other; do
  if "$here/appcast-merge.sh" 1.2.3 "$scratch/$feed.xml"; then exit 1; fi
done
"$here/appcast-merge.sh" 1.2.3 "$scratch/live.xml"
release_verify_feed "$scratch/appcast.xml"
"$here/rollback.sh" --feed 1.2.3 "$scratch/appcast.xml" "$scratch/back.xml"
release_verify_feed "$scratch/back.xml"
"$tools/sign_update" --verify --ed-key-file "$SPARKLE_KEY_FILE" "$scratch/back.xml"
grep -q '1.2.2<' "$scratch/back.xml"
if grep -qF '1.2.3<' "$scratch/back.xml"; then exit 1; fi
cat > "$scratch/gh" <<'SHIM'
#!/bin/bash
set -eu
case "$1 $2" in
  "release view") if [[ "$*" = *assets* ]]; then echo appcast.xml; else echo v1.2.2; fi ;;
  "release download")
    if [[ "$*" = *" -D "* ]]; then cp "$scratch/back.xml" "${!#}/appcast.xml"
    else cp "$scratch/served.xml" "${!#}"; fi ;;
  "release upload") cp "${!#}" "$scratch/served.xml" ;;
  *) exit 99 ;;
esac
SHIM
rm "$scratch/ref"
"$here/rollout-everyone.sh" 1.2.2
release_verify_feed "$scratch/served.xml"
if grep -q phasedRolloutInterval "$scratch/served.xml"; then exit 1; fi
"$tools/sign_update" --verify --ed-key-file "$SPARKLE_KEY_FILE" "$scratch/served.xml"
echo "PASS  signed merge, feed rollback and rollout"
