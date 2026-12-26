import sys

from solara_cli import __version__, identity

DESCRIPTION = f"Start and control {identity.PRODUCT} from the terminal."
SKILLS_DESCRIPTION = f"""\
Install the {identity.COMMAND} agent skill (SKILL.md) so coding agents know how to drive {identity.PRODUCT}.

Targets and where they install (user level; --project uses the current directory):
  general       ~/.agents/skills            ./.agents/skills
  codex         ~/.agents/skills            ./.agents/skills
  claude-code   ~/.claude/skills            ./.claude/skills
  cursor        ~/.cursor/skills            ./.cursor/skills
  opencode      ~/.config/opencode/skills   ./.opencode/skills
"""


def build_parser(*, raycast=False):
    import argparse

    parser = argparse.ArgumentParser(prog=identity.COMMAND, description=DESCRIPTION)
    parser.add_argument("--raycast", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--version", action="version", version=f"{identity.COMMAND} {__version__}")
    commands = parser.add_subparsers(dest="command", metavar="<command>")

    from solara_cli import lifecycle, update

    lifecycle.register(commands, raycast=raycast)
    update.register(commands)
    from solara_cli.commands import TABLE

    tab_command = TABLE["list_tabs"]
    tabs = commands.add_parser(
        "tabs",
        help=f"list {identity.PRODUCT} tabs and sidebar IDs",
        description=tab_command["description"] + " Requires Allow agent access and Allow access from Terminal in Settings > Agents.",
    )
    tabs.add_argument("--data-dir", metavar="DIR", help=f"the {identity.PRODUCT} data dir (default: $SOLARA_DATA_DIR, else the installed app's)")
    tabs.add_argument("--json", action="store_true", help="print the listing as JSON")
    metrics = tabs.add_mutually_exclusive_group()
    for key in ("memory", "cpu"):
        field = tab_command["inputSchema"]["properties"][key]
        metrics.add_argument("--" + key, action="store_true", default=False if key == "memory" else None, help=field["description"])
    from solara_cli import adapters, inventory

    inventory.add_tab_options(tabs)
    tabs.add_argument("--full", action="store_true", help="show whole URLs without shortening")

    skills = commands.add_parser("skills", help=f"install the {identity.COMMAND} agent skill")
    skill_commands = skills.add_subparsers(dest="skills_command", metavar="<command>")
    install = skill_commands.add_parser(
        "install",
        help="install the skill for one or more agents",
        description=SKILLS_DESCRIPTION,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    from solara_cli.skills import TARGETS

    install.add_argument("--target", action="append", choices=sorted(TARGETS), metavar="TARGET", help="general, codex, claude-code, cursor or opencode; repeat for several (default: general)")
    install.add_argument("--project", action="store_true", help="install into the current directory's project folders")

    from solara_cli import scripts_cli, sidebar

    existing = {"tabs": tabs}
    existing.update(inventory.add_parser(commands))
    groups = sidebar.add_parser(commands, existing)
    scripts_cli.add_parser(commands, argparse.RawDescriptionHelpFormatter)
    adapters.register(commands, existing, groups)
    return parser


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    command = next((word for word in argv if word not in ("--raycast", "--json", "--help", "-h")), None)
    if command in ("exec", "mcp"):
        replacement = (f"{identity.COMMAND} tab commands in Terminal" if command == "exec"
                       else "the bundled solara-mcp helper in Settings > Agents > Apps")
        print(f"{identity.COMMAND} {command} was removed, so use {replacement}.", file=sys.stderr)
        return 2
    if argv == ["--version"]:
        print(f"{identity.COMMAND} {__version__}")
        return 0
    parser = build_parser(raycast=argv[:1] == ["--raycast"])
    args = parser.parse_args(argv)
    if args.command in ("start", "quit", "stop", "restart"):
        from solara_cli import lifecycle

        return lifecycle.run(args)
    if args.command == "update":
        from solara_cli import update

        return update.run(args)
    if args.command == "scripts" and not args.raycast:
        from solara_cli import scripts_cli

        return scripts_cli.run(args, parser)
    if args.raycast or getattr(args, "control_command", None):
        from solara_cli import adapters

        return adapters.run(args)
    if args.command == "skills":
        if args.skills_command != "install":
            parser.parse_args(["skills", "--help"])
        from solara_cli.skills import install

        return install(args.target or ["general"], args.project)
    if args.command:
        parser.error("command unavailable")
    parser.print_help()
    return 0
