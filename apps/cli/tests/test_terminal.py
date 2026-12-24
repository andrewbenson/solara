import io
import json
import re
import unittest
from contextlib import redirect_stdout
from pathlib import Path

from solara_cli import terminal

HOSTILE = "a\x1b]52;c;eA==\x07b\x9b2J\u202ec\r\n\tcafé"


class Output(io.StringIO):
    def __init__(self, tty):
        super().__init__()
        self.tty = tty

    def isatty(self):
        return self.tty


class TerminalTests(unittest.TestCase):
    def emit(self, text, tty):
        out = Output(tty)
        with redirect_stdout(out) as stream:
            terminal.emit(text)
            stream.flush()
        return out.getvalue()

    def test_terminals_never_receive_control_sequences(self):
        for text in (HOSTILE, json.dumps({"title": HOSTILE}, ensure_ascii=False)):
            out = self.emit(text, True)
            self.assertFalse(set(out) & set("\x1b\x07\x9b\u202e\r"))
            self.assertIn("café", out)

    def test_pipes_receive_the_exact_text(self):
        self.assertEqual(self.emit(HOSTILE, False), HOSTILE + "\n")

    def test_page_listings_only_print_through_the_shared_filter(self):
        source = Path(terminal.__file__).parent
        for name in ("adapters", "inventory", "sidebar", "tab_memory"):
            text = (source / f"{name}.py").read_text(encoding="utf-8")
            if name == "adapters":
                self.assertIn("terminal.emit(", text)
            else:
                self.assertNotIn("sys.stdout", text)
            self.assertNotIn("sys.stdout.write(", text)
            self.assertIsNone(re.search(r"print\((?!.*file=sys.stderr)", text), name)
