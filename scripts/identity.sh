ac_identity_project="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/apps/browser/macos/Solara.xcodeproj"
ac_identity_settings="$(xcodebuild -showBuildSettings -project "$ac_identity_project" -target Solara-macOS -configuration Release \
  -clonedSourcePackagesDirPath "$(dirname "$ac_identity_project")/../build-identity" 2>/dev/null)" \
  || { echo "error: couldn't read the app's identity from $ac_identity_project (xcodebuild -showBuildSettings)" >&2; exit 1; }
ac_identity() { sed -n "s/^ *$1 = //p" <<<"$ac_identity_settings" | head -1; }
