import hashlib
import plistlib
import sys
from pathlib import Path


def profile_allows(grant, requested):
    allowed = grant if isinstance(grant, list) else [grant]
    values = requested if isinstance(requested, list) else [requested]
    return all(
        any(
            isinstance(pattern, str)
            and (value == pattern or pattern.endswith("*") and value.startswith(pattern[:-1]))
            for pattern in allowed
        )
        for value in values
    )


profile_path, info_path, entitlements_path = map(Path, sys.argv[1:4])
team, identity = sys.argv[4:]
profile = plistlib.loads(profile_path.read_bytes())
grants = profile["Entitlements"]
info = plistlib.loads(info_path.read_bytes())
container = info.get("ACiCloudContainerIdentifier")
bundle = info["CFBundleIdentifier"]
prefix = "com.apple.developer."
requested = {
    prefix + "icloud-container-identifiers": [container],
    prefix + "ubiquity-container-identifiers": [container],
    prefix + "icloud-services": ["CloudDocuments"],
    prefix + "icloud-container-environment": "Production",
    prefix + "ubiquity-kvstore-identifier": f"{team}.{bundle}",
}
missing = [
    key for key, value in requested.items()
    if container != f"iCloud.{bundle}" or not profile_allows(grants.get(key), value)
]
if missing:
    sys.exit(f"error: profile does not grant the iCloud Documents entitlements for {bundle}: {', '.join(missing)}")

public_der_blobs = profile.get("DeveloperCertificates", [])
if not any(hashlib.sha1(der, usedforsecurity=False).hexdigest() == identity.lower() for der in public_der_blobs):
    sys.exit(f"error: the iCloud Documents profile for {bundle} does not include the Developer ID signing certificate")

entitlements = plistlib.loads(entitlements_path.read_bytes())
entitlements.update(requested)
entitlements_path.write_bytes(plistlib.dumps(entitlements))
info["NSUbiquitousContainers"] = {
    container: {
        "NSUbiquitousContainerName": info["CFBundleName"],
        "NSUbiquitousContainerIsDocumentScopePublic": True,
        "NSUbiquitousContainerSupportedFolderLevels": "Any",
    }
}
info_path.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
print(f"iCloud Documents container: {container}")
