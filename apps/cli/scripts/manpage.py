import argparse
import sys
from datetime import date

from solara_cli import __version__, cli, commands, identity


OPEN = (
    "", "start", "bug", "scripts new", "skills install",
)


def escape(text):
    text = " ".join(text.split())
    prefix = r"\&" if text.startswith((".", "'")) else ""
    return prefix + text.translate(str.maketrans({"\\": r"\e", '"': r"\(dq", "'": r"\(aq", "-": r"\-"}))


def value(action):
    name = action.metavar or ("{" + ",".join(map(str, action.choices)) + "}" if action.choices else None)
    name = name or (action.dest.upper() if action.option_strings else action.dest)
    return {0: "", "?": f"[{name}]", "*": f"[{name} ...]", "+": f"{name} [{name} ...]"}.get(action.nargs, name)


def usage(parser, actions):
    def spell(action):
        return " ".join(filter(None, (" | ".join(action.option_strings), value(action))))

    words = [value(action) for action in actions if not action.option_strings]
    grouped = set()
    for group in parser._mutually_exclusive_groups:
        members = [action for action in group._group_actions if action in actions and action.option_strings]
        if len(members) > 1:
            grouped.update(members)
            words.append(("({})" if group.required else "[{}]").format(" | ".join(map(spell, members))))
    for action in actions:
        if action.option_strings and action not in grouped:
            words.append(spell(action) if action.required else f"[{spell(action)}]")
    return " ".join(words)


def access(parser, path):
    name = parser.get_default("control_command")
    if name == "scripts_uninstall":
        return "Terminal access only (even with levels Off)"
    if name:
        return commands.TABLE[name]["access"].title()
    if path == "update":
        check = commands.TABLE["update_check"]["access"].title()
        return f'{commands.TABLE["update"]["access"].title()} (--check requires {check})'
    return "none"


def entries(parser, path="", summary="Show help or print the version"):
    actions = []
    children = []
    for action in parser._actions:
        if action.help == argparse.SUPPRESS:
            continue
        if isinstance(action, argparse._SubParsersAction):
            titles = {item.dest: item.help for item in action._choices_actions}
            for word, child in action.choices.items():
                title = titles.get(word, child.description or word)
                if title != argparse.SUPPRESS:
                    children.append((child, f"{path} {word}".strip(), title))
        else:
            actions.append(action)
    command = f"{identity.COMMAND} {path}".strip()
    if children and len(actions) == 1 and isinstance(actions[0], argparse._HelpAction):
        summary = "Use help to list subcommands"
    yield ".TP 4"
    yield ".B " + escape(command)
    yield escape(access(parser, path) + ".")
    if path == "stop":
        summary = "Alias for solara quit"
    yield escape((summary[:1].upper() + summary[1:]).rstrip(".") + ".")
    if path == "window new":
        yield escape("--private: " + commands.TABLE["new_window"]["inputSchema"]["properties"]["private"]["description"])
    if commands.TABLE.get(parser.get_default("control_command"), {}).get("result") == "diagnostic":
        yield escape(parser.description)
    if path in ("power", "tabs"):
        row = commands.TABLE[parser.get_default("control_command")]
        yield escape(row["description"])
        for key, field in row["inputSchema"]["properties"].items():
            if "description" in field:
                yield escape("--" + key + " " + field["description"])
    if path in ("bookmarks", "pins", "sidebar", "tab elements", "tab back", "tab forward", "tab select", "tab check",
                "tab uncheck", "tab scroll", "tab click", "tab fill-form", "tab wait", "tab type", "tab evaluate", "tab console", "tab network", "tab capture-page", "tab capture-element", "tab pdf", "tab keys", "tab mouse"):
        yield escape(parser.description)
    if path in ("downloads", "download open", "download reveal", "group delete", "tab close-duplicates", "tab sleep-idle"):
        yield escape(commands.TABLE[parser.get_default("control_command")]["description"])
    if path == "start":
        yield escape("Wait up to 30 seconds. An open copy keeps its focus. Use --background to launch without taking focus.")
    if path in ("quit", "restart"):
        yield escape("Owner Terminal only. Lists interruptions and asks first. Outside a terminal, supply --yes.")
        yield escape("Check Solara for a prompt if it stays open for 60 seconds.")
        if path == "restart":
            yield escape("Wait for staged updates before reopening the same bundle. If closed, start Solara.")
    if path == "open":
        yield escape("Leave blank for New Tab, give an HTTP(S) URL or use --search TEXT with the selected search engine.")
    if path == "update":
        yield escape("--check shows the version, size and release highlights when available.")
        yield escape("Without --check, stage the update for the next quit. Ctrl-C stops watching (130) and the download continues.")
        yield escape("Progress redraws in a terminal or prints one line per stage on stderr. --json writes one result to stdout.")
        yield escape("--restart reports interruptions and waits for installation before reopening Solara. Use --yes only with --restart to skip confirmation.")
    yield ".br"
    yield escape(usage(parser, actions))
    for child in children:
        yield from entries(*child)


def render(release_date):
    parser = cli.build_parser()
    command = escape(identity.COMMAND)
    product = escape(identity.PRODUCT)
    body = "\n".join(entries(parser))
    return rf""".TH {command.upper()} 1 "{date.fromisoformat(release_date).isoformat()}" "{product} {escape(__version__)}"
.SH NAME
{command} \- start and control {product} from the terminal
.SH SYNOPSIS
.B {command}
.RI [ command " [" options "]]"
.SH DESCRIPTION
{escape(parser.description)}
Use \-\-json where listed for JSON output.
Use \-h or \-\-help at any level for help without access.
.SH COMMANDS
.na
.nh
Each entry gives the minimum agent access and the arguments after the command.
Read and Act commands reject \-\-port and \-\-ws even if listed.
The tab pin and tab unpin commands reject \-\-dry\-run.
.PP
Use \-\-apply to commit close\-duplicates or sleep\-idle.
Moves and sidebar edits apply by default for the owner terminal.
Use \-\-dry\-run to preview where supported.
{body}
.SH ACCESS
In Settings > Agents, enable Allow agent access and Allow access from Terminal.
The lower of the Terminal and profile levels decides access to each profile.
Read permits queries. Act adds changes. Developer allows page JavaScript,
viewport emulation and network headers and bodies (\-\-include\-bodies).
Installation grants no access.
.PP
Page script tests require Developer in the current profile. Installation requires
Developer in every normal profile. Both require Developer for Terminal.
Tests run after load and cannot inject at document start or into cross-origin frames.
Approved scripts keep running with agent access off. Reinstall unapproved scripts from trusted source.
.SH EXIT STATUS
0 on success, 1 for local errors or failed code, 2 for usage, control or
connection errors, and 3 for an unconfirmed userscript change.
An interrupted command returns 130, and a cancelled one 143.
.SH FILES
.TP
.B ~/Library/Application Support/{escape(identity.BUNDLE_ID)}
Default data directory. Control/v1.sock and Control/cli.key provide Terminal
access.
.TP
.B ~/Library/Application Support/{product}/CLI/current
Active CLI installation.
.SH ENVIRONMENT
.TP
.B SOLARA_DATA_DIR
Override the default data directory. An explicit \-\-data\-dir takes precedence.
.SH EXAMPLES
.nf
{command} current url
{command} tabs \-\-json
{command} update \-\-check
.fi
.SH SEE ALSO
.BR man (1)
"""


if __name__ == "__main__":
    sys.stdout.buffer.write(render(sys.argv[1]).encode("utf-8"))
