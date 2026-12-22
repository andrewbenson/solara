import io
import json
from contextlib import redirect_stderr, redirect_stdout

from solara_cli import cli
from test_control import Peer


class CurrentTests(Peer):
    def invoke(self, *args):
        out, err = io.StringIO(), io.StringIO()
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
