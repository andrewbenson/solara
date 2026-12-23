import sys

from solara_cli import __version__, identity, terminal

DESCRIPTION = f"Start and control {identity.PRODUCT} from the terminal."
EXEC_DESCRIPTION = f"""\
Run Python against the running {identity.PRODUCT}, with top-level await.

In scope:
  browser        pydoll Chrome attached to {identity.PRODUCT} (closing it only drops the connection)
  tab            the web page the user is looking at; NoPageTab on first use when there is none (New Tab)
  tabs           every web page tab (http, https, about, data, blob), plus the ones new_tab opens
  new_tab(url, background=True)   open a tab and return it once the page has loaded
  js(expression, tab=None)        evaluate JavaScript in tab (else the user's tab, else the last new_tab) and return its value
  await pinned() the user's favorites and pinned tabs from {identity.PRODUCT}'s saved session, as dicts
                 (title, url, pinned_url, kind favorite|pinned, folder, profile, parked); no incognito
  await tab_memory() live tab memory as dicts (targetId, title, url, profile, discarded, bytes); token path only
  await history(days=1, limit=200, profile=None, domains=False)
                 recent history per URL, newest first: url, title, visits (in the window), total_visits,
                 last_visit (ISO, local time), profile; domains=True rolls it up per domain.
                 profile is a profile name or its folder under Chromium/ (default: all). Only http(s) pages.
                 Both read {identity.PRODUCT}'s data dir (the token path's, or --data-dir/$SOLARA_DATA_DIR) and need control on.
  By, Key, asyncio and pydoll's exports (Tab, WebElement, PageEvent, NetworkEvent, ...)

The value of the last expression is printed (strings as is, other values as repr, or JSON with --json).
{identity.PRODUCT} keeps running after every exec.

Exit status: 0 done, 1 the code raised or timed out, 2 {identity.PRODUCT} can't be reached or closed the connection, 130 interrupted.

Examples:
  {identity.COMMAND} exec 'await tab.title()'
  {identity.COMMAND} exec 't = await new_tab("https://example.com"); await t.title()'
  {identity.COMMAND} exec -f script.py --json
  echo 'len(tabs)' | {identity.COMMAND} exec -
  {identity.COMMAND} exec 'await history(days=1, domains=True)' --json
"""
EXEC_EPILOG = f"""\
Endpoint: --ws, else --port (plain DevTools servers only), else $SOLARA_CDP_URL, else
<data dir>/Chromium/SolaraControl.json with --data-dir or $SOLARA_DATA_DIR, else the installed {identity.PRODUCT}'s.
"""
SKILLS_DESCRIPTION = f"""\
Install the {identity.COMMAND} agent skill (SKILL.md and a pydoll reference) so coding agents know how to drive {identity.PRODUCT}.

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
    run = commands.add_parser(
        "exec",
        help=f"run Python against the running {identity.PRODUCT}",
        description=EXEC_DESCRIPTION,
        epilog=EXEC_EPILOG,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    run.add_argument("code", nargs="?", metavar="CODE", help="Python code, or - to read it from stdin")
    run.add_argument("-f", "--file", metavar="FILE", help="read the code from FILE")
    run.add_argument("--data-dir", metavar="DIR", help=f"the {identity.PRODUCT} data dir to find (default: $SOLARA_DATA_DIR, else the installed app's)")
    run.add_argument("--port", type=int, metavar="N", help="a plain DevTools server on 127.0.0.1:N (testing)")
    run.add_argument("--ws", metavar="URL", help="a browser WebSocket URL")
    run.add_argument("--timeout", type=float, default=300, metavar="SECONDS", help="stop the code after this long (default 300, 0 for none)")
    run.add_argument("--json", action="store_true", help="print the last value as JSON")

    tabs = commands.add_parser(
        "tabs",
        help=f"list {identity.PRODUCT} tabs and sidebar IDs",
        description=f"List {identity.PRODUCT} tabs using sidebar IDs. Use --memory for the memory inventory. Requires Allow agent access and Allow access from Terminal in Settings > Agents.",
    )
    tabs.add_argument("--data-dir", metavar="DIR", help=f"the {identity.PRODUCT} data dir (default: $SOLARA_DATA_DIR, else the installed app's)")
    tabs.add_argument("--json", action="store_true", help="print the listing as JSON")
    tabs.add_argument("--memory", action="store_true", help="show memory readings for Solara tabs")
    from solara_cli import adapters, inventory, tab_actions
    from solara_cli.commands import TABLE

    inventory.add_tab_options(tabs)
    tabs.add_argument("--full", action="store_true", help="show whole URLs without shortening")
    tabs.add_argument("--port", type=int, metavar="N", help="unsupported: tab memory requires SolaraControl.json")
    tabs.add_argument("--ws", metavar="URL", help="unsupported: tab memory requires SolaraControl.json")

    mcp = commands.add_parser("mcp", help=f"serve {identity.PRODUCT} tools over MCP stdio", description=f"Serve read-only MCP tools for {identity.PRODUCT} through SolaraControl.json. Use --allow-actions to expose browser actions; exec is never exposed.")
    mcp.add_argument("--data-dir", metavar="DIR", help=f"the {identity.PRODUCT} data dir (default: $SOLARA_DATA_DIR, else the installed app's)")
    mcp.add_argument("--profiles", metavar="A,B", help="limit tools to these profile names or IDs")
    mcp.add_argument("--allow-actions", action="store_true", help="expose open, navigate, close and sidebar edit tools")
    mcp_commands = mcp.add_subparsers(dest="mcp_command", metavar="<command>")
    mcp_install = mcp_commands.add_parser("install", help="register read-only MCP tools with an agent")
    from solara_cli.mcp_install import TARGETS as MCP_TARGETS

    mcp_install.add_argument("--target", required=True, choices=MCP_TARGETS, help="agent client to register")
    mcp_install.add_argument("--dry-run", action="store_true", help="preview the read-only registration without writing files")
    mcp_install.add_argument("--project", action="store_true", help="write the current project's client configuration")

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

    from solara_cli import bug, scripts_cli, sidebar

    existing = {"tabs": tabs}
    if not TABLE["open_tab"]["socket"]:
        tab_actions.add_parser(commands)
    if not TABLE["bug"]["socket"]:
        bug.add_parser(commands)
    existing.update(inventory.add_parser(commands))
    groups = sidebar.add_parser(commands, existing)
    scripts_cli.add_parser(commands, argparse.RawDescriptionHelpFormatter)
    adapters.register(commands, existing, groups)
    return parser


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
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
    if args.command == "exec":
        return run_exec(args, parser)
    if args.command == "tabs" and args.memory:
        from solara_cli import tab_memory

        if any((args.window, args.profile, args.group, args.asleep, args.awake)):
            parser.error("--memory cannot be combined with sidebar filters")
        return tab_memory.run(args)
    if args.command in ("tabs", "profiles", "windows", "find", "history"):
        from solara_cli import inventory

        return inventory.run(args)
    if args.command == "open" or getattr(args, "tab_action", None):
        from solara_cli import tab_actions

        return tab_actions.run(args)
    if args.command == "mcp":
        if args.mcp_command == "install":
            from solara_cli.mcp_install import install

            if args.allow_actions or args.profiles or args.data_dir:
                parser.error("mcp install registers read-only defaults; server flags belong in the client configuration")
            return install(args.target, args.project, dry_run=args.dry_run)
        from solara_cli import mcp

        return mcp.run(args)
    if args.command in ("sidebar", "tab", "group", "folder"):
        from solara_cli import sidebar

        return sidebar.run(args)
    if args.command == "skills":
        if args.skills_command != "install":
            parser.parse_args(["skills", "--help"])
        from solara_cli.skills import install

        return install(args.target or ["general"], args.project)
    if args.command == "bug":
        from solara_cli import bug

        return bug.run(args)
    parser.print_help()
    return 0


def read_source(args) -> tuple[str, str]:
    if args.file:
        if args.code not in (None,):
            raise SystemExit(f"{identity.COMMAND} exec: give CODE or -f FILE, not both")
        if args.file == "-":
            return sys.stdin.read(), "<stdin>"
        with open(args.file, encoding="utf-8") as handle:
            return handle.read(), args.file
    if args.code is None or args.code == "-":
        if args.code is None and sys.stdin.isatty():
            raise SystemExit(f"{identity.COMMAND} exec: give CODE, - (stdin) or -f FILE")
        return sys.stdin.read(), "<stdin>"
    return args.code, "<exec>"


def run_exec(args, parser) -> int:
    from solara_cli import redact as redaction

    out = sys.stdout = redaction.RedactingStream(sys.stdout)
    err = sys.stderr = redaction.RedactingStream(sys.stderr)
    redaction.install_log_redaction()
    try:
        return _run_exec(args)
    finally:
        out.drain()
        err.drain()


def _run_exec(args) -> int:
    import asyncio

    from solara_cli.endpoint import EndpointError, data_root, explicit_data_root, resolve

    try:
        source, filename = read_source(args)
    except OSError as error:
        sys.stderr.write(f"{identity.COMMAND} exec: {error}\n")
        return 1

    from solara_cli import runner

    try:
        runner.compile_code(source, filename)
    except SyntaxError as error:
        runner.print_err(runner.format_syntax_error(error))
        return 1
    try:
        endpoint = resolve(ws=args.ws, port=args.port, data_dir=args.data_dir)
        root = explicit_data_root(args.data_dir) if endpoint.explicit else data_root(args.data_dir)
        value = asyncio.run(runner.run_code(source, filename, endpoint, args.timeout or None, root))
    except EndpointError as error:
        runner.print_err(f"{identity.COMMAND}: {error}")
        return 2
    except runner.UserCodeError as error:
        runner.print_err(runner.format_user_error(error))
        return 1
    except runner.ExecTimeout as error:
        runner.print_err(f"{identity.COMMAND} exec: {error}")
        return 1
    except KeyboardInterrupt:
        runner.print_err(f"{identity.COMMAND} exec: interrupted")
        return 130
    except asyncio.CancelledError:
        runner.print_err(f"{identity.COMMAND} exec: terminated")
        return 143
    try:
        text = runner.format_value(value, args.json)
    except (TypeError, ValueError) as error:
        runner.print_err(f"{identity.COMMAND} exec: can't print the result as JSON ({error})")
        return 1
    if text is not None:
        terminal.emit(text + "\n")
    sys.stdout.flush()
    return 0
