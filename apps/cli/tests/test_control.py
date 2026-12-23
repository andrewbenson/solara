import json
import socket
import struct
import tempfile
import threading
import unittest
from pathlib import Path

from solara_cli import control


class Peer(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(dir=".")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).absolute().relative_to(Path.cwd())
        directory = self.root / "Control"
        directory.mkdir(mode=0o700)
        self.key = directory / "cli.key"
        self.key.write_text("synthetic-fixture-only")
        self.key.chmod(0o600)
        self.path = directory / "v1.sock"
        self.server = socket.socket(socket.AF_UNIX)
        self.addCleanup(self.server.close)
        self.server.bind(str(self.path))
        self.path.chmod(0o600)
        self.server.listen()
        self.server.settimeout(2)

    def serve(self, response):
        def run():
            with self.server.accept()[0] as conn:
                conn.settimeout(2)
                with conn.makefile("rb") as stream:
                    size, = struct.unpack(">I", stream.read(4))
                    self.request = json.loads(stream.read(size))
                reply = response(self.request)
                if isinstance(reply, bytes):
                    conn.sendall(reply)
                elif reply is not None:
                    body = json.dumps({"version": 1, "id": self.request["id"], **reply}).encode()
                    conn.sendall(struct.pack(">I", len(body)))
                    for byte in body:
                        conn.sendall(bytes([byte]))

        thread = threading.Thread(target=run)
        thread.start()
        self.addCleanup(thread.join, 3)


class ControlTests(Peer):
    def call(self, **kwargs):
        return control.call("current_text", {}, self.root, **kwargs)

    def test_vector(self):
        example = control.PROTOCOL["examples"]
        self.serve(lambda request: example["success"] | {"id": request["id"]})
        self.assertEqual(self.call(), example["success"]["result"])
        self.assertEqual(self.request | {"id": "fixture"}, example["request"])

    def test_denial_names_the_level_and_where_to_set_it(self):
        cases = [
            ("scripts_install", {}, False, ("Developer", "every normal profile")),
            ("scripts_test", {"url": "https://example.com/"}, False, ("Developer", "Terminal", "profile")),
            ("scripts_uninstall", {}, False, ("Terminal",)),
            ("scripts_list", {}, False, ("Read", "Terminal > Access limit")),
            ("update", {}, False, ("Act", "Terminal > Access limit")),
            ("update_check", {}, False, ("Read", "Terminal > Access limit")),
            ("update_status", {"preview": True}, False, ("Act", "Terminal > Access limit")),
            ("current_text", {}, False, ("Read", "both Terminal and the profile")),
        ]
        for name, arguments, raycast, words in cases:
            with self.subTest(name=name):
                self.serve(lambda _: {"error": {"code": "denied"}})
                with self.assertRaises(control.ControlError) as caught:
                    control.call(name, arguments, self.root, raycast=raycast)
                for word in words:
                    self.assertIn(word, str(caught.exception))
        self.assertIn("both Raycast and", control.refusal("current_text", {}, "Raycast"))

    def test_denial(self):
        self.serve(lambda _: {"error": {"code": "denied"}})
        with self.assertRaises(control.ControlError) as caught:
            self.call()
        self.assertEqual(caught.exception.code, "denied")

    def test_bad_responses(self):
        for reply in (b"", b"\0\0\0\x04{}", b"\xff" * 4, b"\0\0\0\x01\xff",
                      {"id": "other", "result": {}}, {"version": True, "result": {}},
                      {"result": {}, "error": {"code": "denied"}},
                      {"error": {"code": "synthetic-fixture-only"}}, {"result": None}):
            with self.subTest(reply=reply):
                self.serve(lambda _, value=reply: value)
                with self.assertRaises(control.ControlError) as caught:
                    self.call()
                self.assertEqual(caught.exception.code, "protocol")
                self.assertNotIn("synthetic-fixture-only", str(caught.exception))

    def test_invalid_arguments_never_connect(self):
        for command, args in (("unknown", {}), ("current_text", {"profile": "x"}),
                              ("open_tab", {"url": ""}), ("open_tab", {"search": " "}),
                              ("open_tab", {"url": "https://example.org", "search": "cats"}), ("search_history", {"days": float("nan")}),
                              ("close_duplicates", {"dry_run": 1}), ("sidebar_edit", {"operation": "group.delete"})):
            with self.assertRaises(control.ControlError) as caught:
                control.call(command, args, self.root, timeout=0.1)
            self.assertEqual(caught.exception.code, "invalid_arguments")
        self.server.setblocking(False)
        with self.assertRaises(BlockingIOError):
            self.server.accept()

    def test_timeout(self):
        with self.assertRaises(control.ControlError) as caught:
            self.call(timeout=0.05)
        self.assertEqual(caught.exception.code, "timeout")

    def test_private_paths(self):
        for path in (self.key, self.path, self.path.parent):
            mode = path.stat().st_mode
            path.chmod(0o777)
            with self.assertRaises(control.ControlError):
                self.call(timeout=0.1)
            path.chmod(mode)
        other = self.key.rename(self.root / "other")
        self.key.symlink_to(other.absolute())
        with self.assertRaises(control.ControlError):
            self.call(timeout=0.1)
        self.server.setblocking(False)
        with self.assertRaises(BlockingIOError):
            self.server.accept()
