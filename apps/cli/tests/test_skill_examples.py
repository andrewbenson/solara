import re
import shlex
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from solara_cli import adapters, cli, commands, skills


class SkillExamples(unittest.TestCase):
    def test_examples_parse(self):
        parser = cli.build_parser()
        root = skills.skill_source()
        for path in root.rglob("*.md"):
            source = path.read_text(encoding="utf-8")
            examples = re.findall(r"(?:^\s*|`)(solara [^`\n]+)", source, re.MULTILINE)
            if path == root / "SKILL.md":
                self.assertTrue(examples)
                for name in ("start", "quit", "restart"):
                    self.assertIn(name, {shlex.split(example)[1] for example in examples})
            for example in examples:
                with self.subTest(path=path.name, example=example):
                    args = parser.parse_args(shlex.split(example)[1:])
                    if args.command == "start":
                        self.assertTrue(args.background)
                        self.assertFalse(hasattr(args, "control_command"))
                    elif args.command != "exec":
                        adapters.arguments_for(commands.TABLE[args.control_command], args)
