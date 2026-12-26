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
echo '<item><sparkle:shortVersionString>1.2.3</sparkle:shortVersionString><sparkle:version>9</sparkle:version></item>' > "$scratch/appcast.xml"
cat > "$scratch/xcodebuild" <<'SH'
#!/bin/bash
printf '%s\n' 'AC_RELEASE_REPO = fixture/fixture' 'AC_PRODUCT_NAME = Solara' 'AC_NOTES_URL = fixture'
SH
cat > "$scratch/git" <<'SH'
#!/bin/bash
set -eu
case " $* " in
  *" rev-parse "*) echo "$root" ;;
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
test "$(cat "$scratch/actions")" = $'push\npush\ncreate\npush'
if FAIL_CREATE=1 bash "$publish" 1.2.3; then exit 1; fi
test ! -e "$scratch/ref"
test "$(grep -c create "$scratch/actions")" = 2
echo occupied > "$scratch/ref"
cp "$scratch/actions" "$scratch/before"
bash "$publish" 1.2.3 --dry-run --break-lock
cmp "$scratch/before" "$scratch/actions"
test "$(cat "$scratch/ref")" = occupied
