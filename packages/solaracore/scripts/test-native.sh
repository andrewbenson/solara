#!/bin/sh
set -eu
dir=$(mktemp -d "${TMPDIR:-/tmp}/solaracore-tests.XXXXXX")
trap 'rm -rf "$dir"' EXIT
for name in pip-zoom pip-throw password-replace window-sight; do
  "${CXX:-c++}" -std=c++20 -Wall -Werror "tests/$name.test.cc" -o "$dir/$name"
  "$dir/$name"
done
if [ "$(uname -s)" = Darwin ]; then
  for name in tab-strip-observers escape-key key-precedence popup-space tab-insertion; do
    case "$name" in
      escape-key|popup-space) framework=AppKit ;;
      *) framework=Foundation ;;
    esac
    clang++ -std=c++20 -fobjc-arc -Wall -Werror -framework "$framework" "tests/$name.test.mm" -o "$dir/$name"
    "$dir/$name"
  done
else
  echo "Skipping macOS framework tests"
fi
