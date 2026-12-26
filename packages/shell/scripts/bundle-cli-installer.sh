#!/bin/sh
set -eu
source="$PROJECT_DIR/../../../apps/cli/install.sh"
resources="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
mkdir -p "$resources"
install -m 0644 "$source" "$resources/solara-cli-install.sh"
PYTHONPATH="$(dirname "$source")" python3 -B -m solara_cli.skills > "$resources/solara-skill.json"
for name in commands.json control.json; do
  original="$(dirname "$source")/solara_cli/$name"
  install -m 0644 "$original" "$resources/$name"
  cmp "$original" "$resources/$name"
done
sources="$PROJECT_DIR/../../../native/SolaraKit/Sources"
model="$sources/SolaraModel"
helper="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/solara-mcp"
mkdir -p "$(dirname "$helper")"
xcrun swiftc -j 4 -O -swift-version 6 -package-name SolaraKit -target arm64-apple-macos26.0 \
  "$model/AgentSelector.swift" "$model/JS.swift" "$model/JSMap.swift" "$model/JSONValue.swift" "$model/JSONText.swift" "$model/BookmarkString.swift" \
  "$sources"/SolaraMCP/*.swift -o "$helper"
if [ "${CODE_SIGNING_ALLOWED:-YES}" != NO ]; then
  codesign --force --timestamp=none --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$helper"
fi
