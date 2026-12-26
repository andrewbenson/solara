#!/usr/bin/env bash
set -euo pipefail

version="${1:?usage: feed.sh <version> [--before-publish] [app]}"
shift
before=0
if [ "${1:-}" = "--before-publish" ]; then before=1; shift; fi
root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
app="${1:-$(ls -d "$root/dist/$version/export"/*.app 2>/dev/null | head -1 || true)}"

feed="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$app/Contents/Info.plist")"
case "$feed" in
  https://*) ;;
  *) echo "FAIL  feed URL is https  ($feed)"; exit 1 ;;
esac
. "$root/.claude/skills/release/scripts/verify-release.sh"
file="$(mktemp)"
trap 'rm -f "$file"' EXIT
curl -fsSL --max-time 20 --retry 2 "$feed" > "$file"
mode=signed
[ "$before" = 0 ] || mode=published
release_verify_feed "$file" "$mode"
xml="$(cat "$file")"
listed="$(grep -o 'shortVersionString>[^<]*' <<< "$xml" | head -1 | sed 's/.*>//' || true)"
if ! grep -q 'xmlns:sparkle' <<< "$xml"; then
  echo "FAIL  feed is a Sparkle appcast  ($feed)"
  exit 1
fi
if [ $before = 1 ]; then
  echo "PASS  feed answers with an appcast  ($feed, latest ${listed:-none})"
elif [ "$listed" = "$version" ]; then
  echo "PASS  feed lists $version  ($feed)"
else
  echo "FAIL  feed lists $version  ($feed lists ${listed:-nothing})"
  exit 1
fi
