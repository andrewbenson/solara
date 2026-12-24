import plistlib
import shutil
import tempfile
import unittest
from pathlib import Path

from solara_cli import bug, identity

class BugReportLink(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="solara-bug-")).resolve()
        self.addCleanup(shutil.rmtree, self.root, True)

    def fixture_at(self, folder, version, build):
        app = self.root / folder / f"{identity.PRODUCT}.app"
        (app / "Contents").mkdir(parents=True, exist_ok=True)
        with open(app / "Contents" / "Info.plist", "wb") as handle:
            plistlib.dump({"CFBundleIdentifier": identity.BUNDLE_ID, "CFBundleShortVersionString": version, "CFBundleVersion": build}, handle)
        return app

    def test_applications_wins_then_the_newest_copy(self):
        preferred = self.fixture_at("Applications", "0.4.4", "106")
        old = self.fixture_at("Downloads", "0.4.3", "105")
        new = self.fixture_at("Desktop", "0.4.10", "112")
        self.assertEqual(bug.installed_info([preferred, self.fixture_at("HomeApplications", "0.4.9", "111")], [new, old])["CFBundleVersion"], "106")
        self.assertEqual(bug.installed_info([self.root / "none.app", self.fixture_at("HomeApplications2", "0.4.2", "104")], [old, new])["CFBundleVersion"], "104")
        self.assertEqual(bug.installed_info([self.root / "none.app", self.root / "none2.app"], [old, new])["CFBundleVersion"], "112")
        self.assertIsNone(bug.installed_info([self.root / "none.app"], []))
