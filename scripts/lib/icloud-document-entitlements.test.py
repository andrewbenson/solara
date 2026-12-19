import hashlib
import pathlib
import plistlib
import subprocess
import tempfile

script = pathlib.Path(__file__).with_name("icloud-document-entitlements.py")
verify = script.with_name("verify-icloud-documents.py")
bundle = "network.benson.solara"
container = f"iCloud.{bundle}"
team = "TESTTEAM01"
prefix = "com.apple.developer."
public_der = b"test certificate"
identity = hashlib.sha1(public_der, usedforsecurity=False).hexdigest()
grants = {
    prefix + "icloud-container-identifiers": [container],
    prefix + "ubiquity-container-identifiers": [container],
    prefix + "icloud-services": ["CloudDocuments"],
    prefix + "icloud-container-environment": "Production",
    prefix + "ubiquity-kvstore-identifier": f"{team}.{bundle}",
}
with tempfile.TemporaryDirectory() as work:
    profile, info, entitlements = [pathlib.Path(work) / name for name in ("profile", "info", "entitlements")]
    for requested, passes in (({}, False), (grants, True), ({**grants, prefix + "ubiquity-container-identifiers": ["iCloud.wrong"]}, False)):
        profile.write_bytes(plistlib.dumps({"Entitlements": requested, "DeveloperCertificates": [public_der]}))
        info.write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle, "CFBundleName": "Solara", "ACiCloudContainerIdentifier": container}))
        entitlements.write_bytes(plistlib.dumps({}))
        result = subprocess.run(["python3", str(script), profile, info, entitlements, team, identity], capture_output=True)
        assert (result.returncode == 0) == passes, result.stderr
        if passes:
            assert container in plistlib.loads(info.read_bytes())["NSUbiquitousContainers"]
            assert plistlib.loads(entitlements.read_bytes()) == grants
            result = subprocess.run(["python3", str(verify), info, bundle], input=entitlements.read_bytes(), capture_output=True)
            assert result.returncode == 0, result.stderr
            for changed in ({}, {**grants, prefix + "ubiquity-container-identifiers": ["iCloud.wrong"]}):
                result = subprocess.run(["python3", str(verify), info, bundle], input=plistlib.dumps(changed), capture_output=True)
                assert result.returncode != 0
            contents = plistlib.loads(info.read_bytes())
            info.write_bytes(plistlib.dumps({**contents, "NSUbiquitousContainers": {}}))
            result = subprocess.run(["python3", str(verify), info, bundle], input=entitlements.read_bytes(), capture_output=True)
            assert result.returncode != 0
    print("Developer ID profile and signed-app plist fixtures passed")
