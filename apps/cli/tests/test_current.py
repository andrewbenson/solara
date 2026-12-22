import io
import json
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

from solara_cli import cli
from test_control import Peer


class Output(io.StringIO):
    terminal = False

    def isatty(self):
        return self.terminal


class CurrentTests(Peer):
    def invoke(self, *args):
        out, err = Output(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            status = cli.main(["current", *args, "--data-dir", str(self.root)])
        return status, out.getvalue(), err.getvalue()

    def test_pipes(self):
        for field, value in (("url", "https://example.invalid/"), ("text", "café\nsecond line\n")):
            self.serve(lambda _: {"result": {field: value}})
            self.assertEqual(self.invoke(field), (0, value.rstrip("\n") + "\n", ""))
            self.assertEqual(self.request["command"], "current_" + field)
            self.assertEqual(self.request["arguments"], {})

    def test_json(self):
        result = {"text": "hello\nworld", "truncated": False}
        self.serve(lambda _: {"result": result})
        status, out, err = self.invoke("text", "--json")
        self.assertEqual((status, json.loads(out), err), (0, result, ""))

    def test_truncation_warning_stays_off_stdout(self):
        self.serve(lambda _: {"result": {"text": "partial", "truncated": True}})
        status, out, err = self.invoke("text")
        self.assertEqual((status, out), (0, "partial\n"))
        self.assertIn("truncated", err)

    def test_terminal_output_drops_control_sequences_and_pipes_keep_them(self):
        hostile = "a\x1b]52;c;eA==\x07b\x9b2J\u202ec\r\n\tcafé\n"
        for terminal in (True, False):
            for args in (("text",), ("text", "--json")):
                self.serve(lambda _: {"result": {"text": hostile, "truncated": False}})
                with patch.object(Output, "terminal", terminal):
                    status, out, _ = self.invoke(*args)
                self.assertEqual(status, 0)
                if terminal:
                    self.assertFalse(set(out) & set("\x1b\x07\x9b\u202e\r"))
                    self.assertIn("café", out)
                else:
                    self.assertEqual(json.loads(out)["text"] if "--json" in args else out, hostile)

    def test_reject_unexpected_result_fields(self):
        self.serve(lambda _: {"result": {"url": "https://example.invalid", "profile": "hidden"}})
        status, out, err = self.invoke("url", "--json")
        self.assertEqual((status, out), (2, ""))
        self.assertNotIn("hidden", err)

    def test_fail_closed(self):
        for reply in ({"error": {"code": "denied"}}, {"error": {"code": "no_page"}}, {"result": {"url": 42}}):
            self.serve(lambda _, value=reply: value)
            status, out, err = self.invoke("url")
            self.assertEqual((status, out), (2, ""))
            self.assertTrue(err)
            self.assertNotIn("synthetic-fixture-only", err)
