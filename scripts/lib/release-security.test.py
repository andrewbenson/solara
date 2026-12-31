import contextlib
import datetime
import importlib.util
import io
import json
import os
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]


def load(path):
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


chrome = load(ROOT / ".github/scripts/chromium-updates.py")
mac = load(ROOT / "scripts/lib/verify-release-protections.py")
PIN = "159.0.8154.112"
NEXT = "159.0.8154.114"
FIX = "1 security fix. [N/A][<b>123456789</b>] Critical CVE-2026-12345: Incorrect check in File API. Reported by Example"


def post(version, body):
    date = datetime.datetime.now(datetime.timezone.utc).date() - datetime.timedelta(days=7)
    return {"title": {"$t": "Stable Channel Update for Desktop"},
            "published": {"$t": date.isoformat() + "T12:00:00Z"},
            "content": {"$t": f"Stable channel updated to {version} for Mac. {body}"}}


class Chromium(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        patches = root / "engine/patches"
        (patches / "build").mkdir(parents=True)
        (root / chrome.ENV).write_text(f"export CHROMIUM_VERSION={PIN}\n")
        (patches / "series").write_text("chromium fix.patch\n")
        self.file = patches / "fix.patch"
        self.file.write_text("--- a/source\n+++ b/source\n+CVE-2026-12345\n")
        self.entries = [post(NEXT, FIX), post(PIN, "old")]
        self.active = NEXT
        self.rollouts = None
        self.urls = []
        self.log = [{"message": "security changes"}]
        self.down = False
        changes = patch.multiple(chrome, ROOT=root, PATCHES=patches, fetch=self.fetch)
        changes.start()
        self.addCleanup(changes.stop)

    def fetch(self, url):
        self.urls.append(url)
        if "versionhistory" in url:
            if self.down and "/mac/" in url:
                raise OSError("offline")
            return json.dumps({"releases": self.rollouts or [{"version": self.active, "fraction": 0.005},
                                             {"version": "161.0.1.2", "fraction": 0}]})
        if url.startswith(chrome.BLOG):
            return json.dumps({"feed": {"entry": self.entries}})
        if "+log/" in url:
            return ")]}'\n" + json.dumps({"log": self.log})
        raise AssertionError(url)

    def check(self, status, *args):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            result = chrome.main(["--release", *args])
        self.assertEqual(result, status, output.getvalue())
        return output.getvalue()

    def early(self, own=0.995):
        self.entries = [post(PIN, "old")]
        self.rollouts = [{"version": PIN, "fraction": own},
                         {"version": "160.0.8195.44", "fraction": 1 - own},
                         {"version": "160.0.8195.45", "fraction": 1, "pinnable": True}]

    def test_early_stable(self):
        self.early()
        self.assertIn("early stable 160.0.8195.44", self.check(0))
        with patch.object(chrome, "advisories", return_value=[]), patch.object(chrome, "update_issue") as issue:
            with contextlib.redirect_stdout(io.StringIO()):
                chrome.main(["--issue"])
            body, attention = issue.call_args.args
            self.assertTrue(attention)
            self.assertIn("early stable 160.0.8195.44", body)
        self.entries.insert(0, post("160.0.8195.44", FIX))
        self.assertIn("Critical", self.check(1))
        self.entries[1] = post(PIN, FIX)
        self.assertIn("early stable", self.check(0))

    def test_early_post_before_pin(self):
        self.early()
        self.entries.append(post("160.0.8195.44", FIX.replace("Critical", "High")))
        self.assertIn("High CVE-", self.check(1))
        self.entries[0] = post(PIN, FIX)
        self.assertIn("early stable", self.check(0))

    def test_older_milestone_post_before_pin(self):
        self.entries.insert(0, post("158.0.8000.200", "old"))
        self.assertIn("Critical", self.check(1))

    def test_only_older_milestone_posts(self):
        self.entries = [post("158.0.8000.200", "old")]
        with patch.object(chrome, "fetch", side_effect=lambda url: self.fetch(url) if "start-index=2" not in url else json.dumps({"feed": {"entry": []}})):
            self.assertIn("could not tell", self.check(1))

    def test_rollout_by_architecture(self):
        self.early()
        with patch.object(chrome, "serving", side_effect=[{PIN: 0.99, "160.0.8195.44": 0.01},
                                                         {PIN: 0.45, "160.0.8195.44": 0.55}]):
            self.assertIn("mac majority moved", self.check(1))
        self.rollouts = [{"version": PIN, "fraction": 0.4},
                         {"version": "159.0.8154.109", "fraction": 0.4},
                         {"version": "160.0.8195.44", "fraction": 0.2}]
        self.assertIn("early stable", self.check(0))

    def test_majority_moved(self):
        self.early(0.49)
        self.assertIn("majority moved", self.check(1))
        self.early(0.5)
        self.assertIn("no majority", self.check(1))

    def test_milestone_dropped(self):
        self.early(0)
        self.assertIn("no longer served", self.check(1))

    def test_early_source_down(self):
        self.early()
        self.down = True
        self.assertIn("mac: offline", self.check(1))
        self.down = False
        self.entries = []
        self.assertIn("could not tell", self.check(1))

    def test_control_builds(self):
        self.entries.pop(0)
        self.log = [{"message": "Incrementing VERSION to " + tag} for tag in (NEXT, "159.0.8154.113")]
        self.assertIn("Up to date.", self.check(0))
        self.log[1]["message"] = "other change"
        self.assertIn("could not tell", self.check(1))

    def test_promotion_counts(self):
        rows = " ".join(FIX.split("fix. ")[1].replace("12345:", f"{i}:") for i in range(10000, 10012))
        self.entries[0] = post(NEXT, "159 Security Fixes and Rewards. This update includes 1<b>2</b> security fixes. " + rows)
        output = self.check(1)
        self.assertNotIn("could not tell", output)
        self.assertEqual(output.count("Critical CVE-"), 12)

    def test_current(self):
        self.entries.pop(0)
        self.active = PIN
        self.assertIn("Up to date.", self.check(0))
        for platform in ("mac_arm64", "mac"):
            self.assertTrue(any("/" + platform + "/" in url for url in self.urls))

    def test_bump(self):
        self.active = "159.0.8154.113"
        self.entries = [post(PIN + "/.113", FIX)]
        self.log = [{"message": "Incrementing VERSION to " + self.active + "\n\nmetadata"}]
        self.assertIn("Up to date.", self.check(0))
        self.log.append({"message": "other change"})
        self.assertIn("Critical", self.check(1))
        self.log = []
        self.assertIn("could not tell", self.check(1))

    def test_missing(self):
        self.assertIn("Critical CVE-2026-12345 (crbug 123456789) — File API, public for 7 days", self.check(1))

    def test_earlier_release(self):
        self.entries.insert(0, post("159.0.8154.116", FIX.replace("Critical", "Low").replace("12345:", "11111:")))
        self.active = "159.0.8154.116"
        self.assertIn("Critical", self.check(1))
        self.entries.pop(1)
        self.assertIn("Low", self.check(0))

    def test_high_and_medium(self):
        for severity, code in (("High", 1), ("Medium", 0)):
            self.entries[0] = post(NEXT, FIX.replace("Critical", severity))
            self.assertIn(severity, self.check(code))

    def test_missing_feed_page(self):
        self.entries.pop()
        with patch.object(chrome, "fetch", side_effect=lambda url: self.fetch(url) if "start-index=2" not in url else "{}"):
            output = self.check(1)
            self.assertIn("could not tell", output)
            self.assertIn("Critical", output)

    def test_backports(self):
        for header in ("Bug: 123456789", "Fix CVE-2026-12345"):
            self.file.write_text(header + "\ndiff --git a/a b/a\n")
            self.assertIn("Up to date.", self.check(0))
        self.file.write_text("Bug: 1234567890\n")
        self.assertIn("Critical", self.check(1))

    def test_incomplete(self):
        for text in ("changed shape", FIX.replace("1 security fix", "2 security fixes"), FIX.replace("Critical", "New")):
            self.entries[0] = post(NEXT, text)
            self.assertIn("could not tell", self.check(1))
        self.entries.pop(0)
        self.assertIn("could not tell", self.check(1))

    def test_source_failure(self):
        self.down = True
        self.assertIn("could not tell: mac: offline", self.check(1))
        self.assertIn("reviewed exception", self.check(0, "--override", "reviewed exception"))

    def test_override(self):
        self.assertIn("approved backport", self.check(0, "--override", "approved backport"))
        for args in (["--override"], ["--override", "  "]):
            with self.assertRaises(SystemExit) as error, contextlib.redirect_stderr(io.StringIO()):
                chrome.main(["--release", *args])
            self.assertNotEqual(error.exception.code, 0)

    def test_issue(self):
        old = dict(title=chrome.OLD_TITLE, author={"login": "app/github-actions"}, number=42, state="CLOSED", body="")
        with patch.object(chrome, "run", side_effect=[json.dumps([old]), "", ""]) as run:
            chrome.update_issue("new", True)
            self.assertEqual([call.args[2] for call in run.call_args_list], ["list", "edit", "reopen"])

    def test_shell(self):
        with tempfile.TemporaryDirectory() as directory:
            script = Path(directory) / "python3"
            script.write_text('#!/bin/sh\necho "$@"\nexit 47\n')
            script.chmod(0o755)
            env = dict(os.environ, PATH=directory + ":" + os.environ["PATH"], SOLARA_RELEASE_UNSIGNED="0")
            for args in (["1.2.3"], ["1.2.3-nightly.1", "--channel", "nightly", "--phase", "build"], ["--help"]):
                result = subprocess.run([ROOT / "scripts/release.sh", *args], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0 if args == ["--help"] else 47)
                self.assertEqual("chromium-updates.py --release" in result.stdout, args != ["--help"])


class Protections(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.app = Path(tmp.name).resolve() / "Solara.app"
        self.binary = self.app / "Contents/MacOS/Solara"
        self.binary.parent.mkdir(parents=True)
        self.binary.write_bytes(bytes.fromhex("cffaedfe"))
        for framework in ("Sparkle", "Chromium Framework"):
            versions = self.app / "Contents/Frameworks" / (framework + ".framework") / "Versions"
            (versions / "A").mkdir(parents=True)
            (versions / "Current").symlink_to("A")
        self.details = "CodeDirectory v=20500 size=123 flags=0x10000(runtime) hashes=4"

    def test_runtime(self):
        mac.check_signature(self.details, b"", set())
        with self.assertRaisesRegex(ValueError, "runtime"):
            mac.check_signature("flags=0x0(none) runtime", b"", set())

    def test_grants(self):
        for key in ("cs.disable-library-validation", "get-task-allow", "cs.allow-jit", "unexpected"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                mac.check_signature(self.details, plistlib.dumps({"com.apple.security." + key: True}), set())
        mac.check_signature(self.details, plistlib.dumps({"com.apple.security.cs.allow-jit": True}), mac.JIT)
        for name in ("renderer", "gpu"):
            grants = ROOT / f"packages/solaracore/scripts/signing/{name}.entitlements"
            self.assertEqual(set(plistlib.loads(grants.read_bytes())), mac.JIT)
        for name in ("Solara", "Solara-ICloudPasskeys"):
            grants = ROOT / f"apps/browser/macos/Solara-macOS/{name}.entitlements"
            mac.check_signature(self.details, grants.read_bytes(), mac.APP)

    def loads(self, command, path):
        field = "path" if command == "LC_RPATH" else "name"
        data = f"Load command 0\n      cmd {command}\n  {field} {path} (offset 12)\nLoad command 1\n cmd LC_CODE_SIGNATURE\n"
        mac.check_loads(self.app, self.binary, data)

    def test_rpaths(self):
        self.loads("LC_RPATH", "@executable_path/../Frameworks")
        for path in ("/tmp", "@loader_path/../../../outside", "@rpath/Other", "/usr/lib/../../tmp"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                self.loads("LC_RPATH", path)

    def test_dependencies(self):
        for path in ("/usr/lib/libSystem.B.dylib", "@rpath/Sparkle.framework/Versions/B/Sparkle",
                     "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation"):
            self.loads("LC_LOAD_DYLIB", path)
        for path in ("@rpath/../../Other", "/opt/local/lib", "relative", "/usr/library/x"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                self.loads("LC_LOAD_WEAK_DYLIB", path)
        with self.assertRaises(ValueError):
            mac.check_loads(self.app, self.binary, "changed shape")

    def test_nested_slices(self):
        paths = mac.inventory(self.app)
        renderer = next(path for path in paths if path.name == "Solara Helper (Renderer)")
        self.assertEqual(paths[renderer], mac.JIT)
        self.assertEqual(paths[next(path for path in paths if path.name == "Solara Helper (Alerts)")], set())
        renderer.parent.mkdir(parents=True)
        renderer.write_bytes(self.binary.read_bytes())
        loads = "Load command 0\n cmd LC_CODE_SIGNATURE\n"
        seen = []
        tools = []

        def command(args, **kwargs):
            if args[0] == "lipo":
                return subprocess.CompletedProcess(args, 0, b"arm64 x86_64")
            if args[0] == "otool":
                tools.append(args)
                return subprocess.CompletedProcess(args, 0, loads.encode())
            arch = args[args.index("--arch") + 1]
            seen.append(arch)
            flags = self.details if arch == "arm64" else "flags=0x0(none)"
            return subprocess.CompletedProcess(args, 0, plistlib.dumps(dict.fromkeys(mac.JIT, True)), flags.encode())

        with patch.object(mac.subprocess, "run", side_effect=command), self.assertRaisesRegex(ValueError, "runtime"):
            mac.inspect_code(self.app, renderer, paths[renderer])
        self.assertEqual(seen, ["arm64", "x86_64"])
        self.assertEqual(tools, [("otool", "-m", "-arch", arch, "-l", renderer) for arch in seen])

    def test_all_problems(self):
        for name in ("first", "second"):
            (self.app / name).write_bytes(self.binary.read_bytes())
        grants = plistlib.dumps({"get-task-allow": True, "com.apple.security.cs.disable-library-validation": True})
        with patch.object(mac, "inspect_code", side_effect=lambda *_: mac.check_signature("", grants, set())):
            with self.assertRaises(ValueError) as raised:
                mac.verify(self.app)
        for issue in ("first", "second", "runtime", "get-task-allow", "library validation", "unexpected entitlements"):
            self.assertIn(issue, str(raised.exception))

    def test_inventory(self):
        with patch.object(mac, "inspect_code") as inspect:
            mac.verify(self.app)
            inspect.assert_any_call(self.app, self.binary, mac.APP)
            extra = self.app / "extra"
            extra.write_bytes(self.binary.read_bytes())
            with self.assertRaisesRegex(ValueError, "unknown"):
                mac.verify(self.app)
            extra.write_text("unexpected script")
            extra.chmod(0o755)
            with self.assertRaisesRegex(ValueError, "unknown"):
                mac.verify(self.app)
            extra.unlink()
            extra.symlink_to(self.app.parent)
            with self.assertRaisesRegex(ValueError, "symlink"):
                mac.verify(self.app)


if __name__ == "__main__":
    unittest.main()
