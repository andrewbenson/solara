#!/bin/sh
set -eu
source="$PROJECT_DIR/../../../apps/cli/install.sh"
resources="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
mkdir -p "$resources"
install -m 0644 "$source" "$resources/solara-cli-install.sh"
for name in commands.json control.json; do
  original="$(dirname "$source")/solara_cli/$name"
  install -m 0644 "$original" "$resources/$name"
  cmp "$original" "$resources/$name"
done
