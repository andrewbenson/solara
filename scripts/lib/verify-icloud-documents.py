import plistlib
import sys
from pathlib import Path

info = plistlib.loads(Path(sys.argv[1]).read_bytes())
container = f"iCloud.{sys.argv[2]}"
entitlements = plistlib.loads(sys.stdin.buffer.read())
if (
    info.get("ACiCloudContainerIdentifier") != container
    or container not in info.get("NSUbiquitousContainers", {})
    or container not in entitlements.get("com.apple.developer.ubiquity-container-identifiers", [])
    or container not in entitlements.get("com.apple.developer.icloud-container-identifiers", [])
    or "CloudDocuments" not in entitlements.get("com.apple.developer.icloud-services", [])
):
    sys.exit(f"error: Developer ID app is missing the signed iCloud Documents configuration for {container}")
print(f"Verified signed iCloud Documents container: {container}")
