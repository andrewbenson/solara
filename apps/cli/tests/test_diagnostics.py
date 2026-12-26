import contextlib
import io
import json
import stat
from pathlib import Path

from scripts import manpage
from solara_cli import cli, commands, control
from test_control import Peer


class Diagnostics(Peer):
    def run_cli(self, *words):
        with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
            status = cli.main(["tab", *words, "--data-dir", str(self.root)])
        return status, out.getvalue()

    def test_catalog_and_files(self):
        manual = manpage.render("2026-12-26").replace(r"\-", "-")
        repo = Path(__file__).resolve().parents[3]
        for name in ("performance", "page_memory", "heap_snapshot", "cpu_profile", "audit_page"):
            row = commands.TABLE[name]
            with contextlib.redirect_stdout(io.StringIO()) as out, self.assertRaises(SystemExit):
                cli.main([*row["cli"].split(), "--help"])
            for text in (manual, " ".join(out.getvalue().split())):
                self.assertIn(row["description"], text)
            for doc in ("docs/cli.md", "apps/cli/solara_cli/skill/SKILL.md"):
                text = (repo / doc).read_text()
                self.assertIn("solara " + row["cli"] + " ", text)
                for key in row["inputSchema"]["properties"].keys() - {"target_id"}:
                    self.assertIn("--" + key.replace("_", "-"), text)
            if "fileExtension" in row:
                self.assertIn("page contents", row["description"])
                for flag in ("--output", "--overwrite"):
                    self.assertIn(flag, out.getvalue())
                    self.assertIn(flag, manual)

    def test_private_export(self):
        path = self.root / "trace.json"
        args = ("performance", "T", "--reload", "--output", str(path))
        def respond():
            self.serve(lambda _: {"result": dict(summary="Measured", artifact=dict(traceEvents=[{"name": "event"}]))})
        respond()
        self.assertEqual(self.run_cli(*args), (0, "Untrusted page data\nMeasured\n"))
        self.assertEqual(self.request["arguments"], dict(target_id="T", reload=True, artifact=True))
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual(json.loads(path.read_text())["traceEvents"][0]["name"], "event")
        path.write_text("original")
        self.assertEqual(self.run_cli(*args)[0], 2)
        self.assertEqual(path.read_text(), "original")
        link = self.root / "old"
        path.rename(link)
        path.symlink_to("old")
        self.assertEqual(self.run_cli(*args)[0], 2)
        respond()
        self.assertEqual(self.run_cli(*args, "--overwrite")[0], 0)
        self.assertEqual(link.read_text(), "original")
        self.assertFalse(path.is_symlink())
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

    def test_memory_has_no_graph_or_file_options(self):
        for option in ("--output", "--compare", "--artifact", "--overwrite"):
            with self.assertRaises(SystemExit):
                self.run_cli("memory", "T", option, "before.heapsnapshot")
        self.serve(lambda _: {"result": dict(summary="Compared", bytes=130, elements=5, listeners=2)})
        self.assertEqual(self.run_cli("memory", "T", "--baseline-bytes", "120")[0], 0)
        self.assertEqual(self.request["arguments"], dict(target_id="T", baseline_bytes=120))

    def test_recordings_fail_closed(self):
        for command, suffix in [("heap-snapshot", ".heapsnapshot"), ("cpu-profile", ".cpuprofile")]:
            path = self.root / ("page" + suffix)
            for reply in ({"error": {"code": "shared_renderer"}}, {"result": {"summary": "missing file"}}):
                self.serve(lambda _: reply)
                self.assertEqual(self.run_cli(command, "T", "--output", str(path))[0], 2)
                self.assertFalse(path.exists())
            self.assertEqual(self.run_cli(command, "T", "--output", "wrong.json")[0], 2)
        for name in ("cpu_profile", "heap_snapshot"):
            for invalid in ({"output": "local"}, {"fd": 3}, {"artifact": True}, {"seconds": 26}):
                with self.assertRaises(control.ControlError) as error:
                    control.call(name, dict(target_id="T", **invalid), self.root)
                self.assertEqual(error.exception.code, "invalid_arguments")

    def test_engine_files_pass_as_private_descriptors(self):
        import os
        import socket
        import struct
        import tempfile
        import threading

        for name, ext in (("heap-snapshot", ".heapsnapshot"), ("cpu-profile", ".cpuprofile")):
            path = self.root / ("page" + ext)
            payload = b"native" * 100000

            def respond():
                with self.server.accept()[0] as client, tempfile.TemporaryFile(dir=self.root) as source:
                    client.settimeout(2)
                    with client.makefile("rb") as stream:
                        size, = struct.unpack(">I", stream.read(4))
                        request = json.loads(stream.read(size))
                    source.write(payload)
                    source.flush()
                    os.fchmod(source.fileno(), 0o600)
                    answer = json.dumps(dict(version=1, id=request["id"], result={"summary": "OK"})).encode()
                    socket.send_fds(client, [struct.pack(">I", len(answer)) + answer], [source.fileno()])
                    self.request = request

            args = [name, "T", "--output", str(path)]
            for overwrite in (False, True):
                if overwrite:
                    path.write_bytes(b"original")
                    self.assertEqual(self.run_cli(*args)[0], 2)
                    self.assertEqual(path.read_bytes(), b"original")
                    args.append("--overwrite")
                thread = threading.Thread(target=respond)
                thread.start()
                self.addCleanup(thread.join, 3)
                self.assertEqual(self.run_cli(*args), (0, "Untrusted page data\nOK\n"))
                thread.join(3)
                self.assertEqual(self.request["arguments"], {"target_id": "T"})
                self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
                self.assertEqual(path.read_bytes(), payload)

    def test_bounds(self):
        for args in ({"seconds": 0}, {"seconds": 26}, {"reload": True, "seconds": 1}, {"output": "local"}):
            with self.assertRaises(control.ControlError) as error:
                control.call("performance", dict(target_id="T", **args), self.root)
            self.assertEqual(error.exception.code, "invalid_arguments")
        self.serve(lambda _: {"result": dict(summary="Measured", artifact={"traceEvents": ["x" * 262144]})})
        with self.assertRaises(control.ControlError) as error:
            control.call("performance", dict(target_id="T", artifact=True), self.root)
        self.assertEqual(error.exception.code, "protocol")
