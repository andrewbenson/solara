import io
import json
import shlex
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

from solara_cli import cli, commands, control
from test_control import Peer


URL = "https://example.invalid/"
SCRIPT_COMMANDS = {"scripts_install", "scripts_test", "scripts_list", "scripts_uninstall"}
CASES = {
    "list_elements": ("tab elements T", dict(target_id="T")),
    "back_tab": ("tab back T", dict(target_id="T")),
    "forward_tab": ("tab forward T", dict(target_id="T")),
    "select_option": ("tab select T 'label=Plan' Gold", dict(target_id="T", selector="label=Plan", option="Gold")),
    "check_box": ("tab check T @abc", dict(target_id="T", selector="@abc")),
    "uncheck_box": ("tab uncheck T '#box'", dict(target_id="T", selector="#box")),
    "scroll_page": ("tab scroll T --by -120", dict(target_id="T", by=-120)),
    "capture_page": ("tab capture-page T", dict(target_id="T")),
    "capture_element": ("tab capture-element T button", dict(target_id="T", selector="button")),
    "print_pdf": ("tab pdf T --first 3 --last 5", dict(target_id="T", first=3, last=5)),
    "wait_tab": ("tab wait T --visible '#ready'", dict(target_id="T", visible="#ready", timeout_ms=5000, loaded=False)),
    "click": ("tab click T button", dict(target_id="T", selector="button")),
    "type_text": ("tab type T input cats", dict(target_id="T", selector="input", text="cats")),
    "fill_form": ("""tab fill-form T '{"selector":"[name=a]","value":"b=c"}' '{"selector":"d","value":""}'""",
                  dict(target_id="T", fields=[dict(selector="[name=a]", value="b=c"), dict(selector="d", value="")])),
    "console": ("tab console T", dict(target_id="T", duration_ms=1000)),
    "network": ("tab network T --duration-ms 250", dict(target_id="T", duration_ms=250, include_bodies=False)),
    "evaluate": ("tab evaluate T 2+2", dict(target_id="T", expression="2+2")),
    "performance": ("tab performance T --seconds 2", dict(target_id="T", seconds=2, reload=False)),
    "page_memory": ("tab memory T", dict(target_id="T")),
    "heap_snapshot": ("tab heap-snapshot T", dict(target_id="T")),
    "cpu_profile": ("tab cpu-profile T", dict(target_id="T")),
    "audit_page": ("tab audit T", dict(target_id="T")),
    "emulate": ("tab emulate T 320 640 --mobile", dict(target_id="T", width=320, height=640, mobile=True, duration_ms=1000)),
    "power": ("power --seconds 3", dict(seconds=3)),
    "list_tabs": ("tabs --window W --profile P --group G --asleep", dict(window="W", profile="P", group="G", asleep=True, awake=False, memory=False)),
    "list_sidebar": ("sidebar", {}),
    "read_tab": ("tab read T", dict(id="T")),
    "screenshot_tab": ("tab screenshot T", dict(id="T")),
    "search_history": ("history cats --domains", dict(query="cats", domains=True, days=1, limit=200)),
    "open_tab": (f"open {URL} --profile P --window W --background", dict(url=URL, profile="P", window="W", background=True, focus=False)),
    "navigate_tab": (f"tab navigate T {URL}", dict(id="T", url=URL)),
    "close_tab": ("tab close T", dict(id="T")),
    "delete_group": ("group delete G", dict(id="G")),
    "sidebar_edit": ("sidebar edit tab.move --id A --to-window W", dict(operation="tab.move", id="A", toWindow="W")),
    "list_windows": ("windows --profile P", dict(profile="P")),
    "list_profiles": ("profiles", {}),
    "list_pins": ("pins", {}),
    "list_bookmarks": ("bookmarks", {}),
    "list_downloads": ("downloads", {}),
    "find": ("find cats --pins", dict(query="cats", tabs=False, history=False, pins=True, days=7, limit=200)),
    "current_url": ("current url", {}),
    "current_text": ("current text", {}),
    "activate_tab": ("tab activate A", dict(id="A", focus=False)),
    "reload_tab": ("tab reload A --bypass-cache", dict(id="A", bypass_cache=True)),
    "duplicate_tab": ("tab duplicate A", dict(id="A")),
    "mute_tab": ("tab mute A --unmute", dict(id="A", unmute=True)),
    "run_command": ("run 'Duplicate Tab' --window W", dict(name="Duplicate Tab", window="W", list=False, focus=False)),
    "reopen_tabs": ("reopen 2", dict(count=2, focus=False)),
    "wake_tab": ("wake A", dict(id="A")),
    "split_tabs": ("split A B C", dict(tabs=["A", "B", "C"], separate=False, focus=False)),
    "little_window": (f"little {URL}", dict(url=URL, focus=False)),
    "sleep_tab": ("tab sleep A", dict(id="A")),
    "pin_tab": ("tab pin A", dict(id="A")),
    "unpin_tab": ("tab unpin A", dict(id="A")),
    "close_duplicates": ("tab close-duplicates", dict(dry_run=True)),
    "sleep_idle": ("tab sleep-idle", dict(minutes=30, dry_run=True)),
    "new_window": ("window new", dict(focus=False)),
    "close_window": ("window close W", dict(id="W")),
    "move_tab": ("window move A W", dict(id="A", window="W")),
    "switch_profile": ("profile switch P", dict(profile="P", focus=False)),
    "add_bookmark": (f"bookmark add {URL} --title Cats", dict(url=URL, title="Cats")),
    "delete_folder": ("folder delete F", dict(id="F")),
    "move_bookmark": ("bookmark move B F", dict(id="B", parent="F")),
    "rename_bookmark": ("bookmark rename B Cats", dict(id="B", title="Cats")),
    "open_download": ("download open D", dict(id="D")),
    "reveal_download": ("download reveal D", dict(id="D")),
    "pause_download": ("download pause D", dict(id="D")),
    "resume_download": ("download resume D", dict(id="D")),
    "remove_bookmark": ("bookmark remove B", dict(id="B")),
    "cancel_download": ("download cancel D", dict(id="D")),
    "config_get": ("config get theme", dict(key="theme")),
    "config_list": ("config list", {}),
    "config_set": ("config set compact true", dict(key="compact", value="true")),
    "bug": ("bug --no-open", {}),
}


def fixture(kind):
    results = {
        "power": dict(appMW=12, tabsMW=3, helpersMW=4, totalMW=19, seconds=3, screenIncluded=False, groups=[], blockedProfiles=2),
        "elements": dict(untrusted=True, elements=[dict(ref="@abc", role="button", name="Save", state="enabled")], truncated=False),
        "messages": {"messages": [], "coverageMs": 1000, "overflow": 0, "incomplete": 0},
        "requests": {"requests": [], "coverageMs": 250, "overflow": 0, "incomplete": 0},
        "diagnostic": {"summary": "Example"},
        "evaluation": {"value": "4"},
        "receipt": {"success": True},
        "url": {"url": URL},
        "text": {"text": "cats"},
        "page": dict(title="Cats", url=URL, text="cats", truncated=False),
        "png": dict(mimeType="image/png", data="iVBORw0KGgo="),
        "pdf": dict(mimeType="application/pdf", data="JVBERi0="),
        "image": dict(mimeType="image/png", data="Y2F0cw=="),
        "setting": dict(key="theme", value="dark"),
        "settings": dict(settings={"theme": "dark"}),
        "sidebar": dict(profiles=[], windows=[], groups=[], folders=[], tabs=[], blockedProfiles=2),
    }
    return results.get(kind, {kind: [{"id": "A", "title": "Cats"}], "blockedProfiles": 2})


class SocketCommands(Peer):
    def disable(self, *names):
        for name in names:
            gate = patch.dict(commands.TABLE[name], socket=False)
            gate.start()
            self.addCleanup(gate.stop)

    def enable(self, *names):
        for name in names:
            gate = patch.dict(commands.TABLE[name], socket=True)
            gate.start()
            self.addCleanup(gate.stop)

    def invoke(self, command):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            try:
                status = cli.main([*shlex.split(command), "--data-dir", str(self.root)])
            except SystemExit as error:
                status = error.code
        return status, out.getvalue(), err.getvalue()

    def test_menu_and_workspace_options(self):
        row = dict(name="reload", title="Reload Page", shortcut="⌘R", available=False)
        self.serve(lambda _: {"result": dict(success=True, commands=[row])})
        self.assertEqual(self.invoke("run --list"), (0, "reload\tReload Page\t⌘R\tdisabled\n", ""))
        self.serve(lambda _: {"error": {"code": "unsupported", "reason": "quit is excluded. Quits the app"}})
        status, out, err = self.invoke("run quit")
        self.assertEqual((status, out), (2, ""))
        self.assertIn("quit is excluded. Quits the app", err)
        for code, reason in [("no_match", "Unknown"), ("ambiguous", "Ambiguous")]:
            self.serve(lambda _: {"error": {"code": code, "commands": ["reload", "forceReload"]}})
            status, out, err = self.invoke("run rel")
            self.assertEqual((status, out), (2, ""))
            self.assertIn(reason, err)
            self.assertIn("forceReload", err)
        for command in ("run", "run reload --list", "run --list --focus", "split A", "split A A", "split --separate A B",
                        "split A B C D", "little file:///bad", "reopen 0", "reopen 101"):
            with self.subTest(command=command), patch("solara_cli.control.call") as call:
                self.assertEqual(self.invoke(command)[0], 2)
                call.assert_not_called()

    def test_wait_disconnect_before_any_reply(self):
        self.serve(lambda _: None)
        status, out, err = self.invoke("tab wait T --visible input")
        self.assertEqual((status, out), (2, ""))
        self.assertIn("Wait interrupted", err)
        for data in (b"\x00", b"\x00\x00\x00\x04", b"\x00\x00\x00\x04{}"):
            self.serve(lambda _: data)
            self.assertEqual(self.invoke("tab wait T"), (2, "", control.PROTOCOL["errors"]["protocol"] + "\n"))

    def test_wait_conditions_and_refusals(self):
        for option, condition, level in [("--url https://example.test/", "url", "Read"), ("--loaded", "load", "Read"),
                                         ("--visible input", "visible", "Developer"), ("--present input", "present", "Developer")]:
            command = f"tab wait T {option} --timeout-ms 42"
            self.serve(lambda _: {"result": {"success": True}})
            self.assertEqual(self.invoke(command)[0], 0)
            self.assertEqual(self.request["arguments"]["timeout_ms"], 42)
            self.serve(lambda _: {"error": {"code": "wait_" + condition}})
            status, out, err = self.invoke(command)
            self.assertEqual((status, out), (2, ""))
            self.assertIn(condition, err.lower())
            self.assertIn("timed out", err.lower())
            self.serve(lambda _: {"error": {"code": "denied"}})
            self.assertIn(level, self.invoke(command)[2])
        for options in ("--timeout-ms 0", "--timeout-ms 25001", "--loaded --present input",
                        "--visible input --url https://a.test", "--present a --visible b", "--url file:///x"):
            self.assertEqual(self.invoke("tab wait T " + options)[0], 2)
        for developer in (False, True):
            tool = next(t for t in commands.tools(developer=developer) if t["name"] == "wait_tab")
            self.assertEqual(tool["annotations"]["readOnlyHint"], not developer)
            self.assertEqual(tool["annotations"]["idempotentHint"], not developer)
            self.assertEqual(tool["annotations"]["destructiveHint"], developer)
            for key in ("visible", "present"):
                self.assertEqual(key in tool["inputSchema"]["properties"], developer)

    def test_elements_and_ambiguous_matches(self):
        result = dict(fixture("elements"), truncated=True)
        self.serve(lambda _: {"result": result})
        status, out, err = self.invoke("tab elements T")
        self.assertEqual((status, out), (0, "Untrusted page data\n@abc  button  Save  enabled\n"))
        self.assertIn("truncated", err)
        result["elements"].append(dict(result["elements"][0], ref="@def"))
        self.serve(lambda _: {"error": {"code": "ambiguous", "matches": result}})
        status, out, err = self.invoke("tab click T text=Save")
        self.assertEqual((status, out), (2, ""))
        for word in ("@abc", "@def", "Multiple", "truncated"):
            self.assertIn(word, err)
        result["elements"][0]["value"] = "secret"
        for reply in [{"result": result}, {"error": {"code": "ambiguous", "matches": result}}]:
            self.serve(lambda _: reply)
            self.assertEqual(self.invoke("tab elements T"), (2, "", control.PROTOCOL["errors"]["protocol"] + "\n"))
        self.serve(lambda _: {"error": {"code": "stale_ref"}})
        self.assertIn("Stale", self.invoke("tab click T @old")[2])

    def test_legacy_app_refuses_extended_selectors(self):
        def legacy(request):
            return {"error": {"code": "invalid_arguments" if request["command"] in CASES else "unsupported"}}

        for command in ("click T @abc", "type T label=Name cat", "wait T --visible text=Save",
                        "capture-element T @abc", """fill-form T '{"selector":"@abc","value":"cat"}'"""):
            with self.subTest(command=command):
                self.serve(legacy)
                self.assertEqual(self.invoke("tab " + command), (2, "", control.PROTOCOL["errors"]["unsupported"] + "\n"))
                self.assertTrue(self.request["command"].startswith("elements."))

    def test_selector_data_and_scroll_modes(self):
        hostile = """'");globalThis.ran=true;(`$\\雪"""
        for selector in (hostile, "label=" + hostile, "text=" + hostile, "@abc"):
            for spelling in ("click T", "wait T --present", "capture-element T", "scroll T --selector", "type T"):
                kind = "png" if spelling.startswith("capture") else "receipt"
                self.serve(lambda _: {"result": fixture(kind)})
                status, _, err = self.invoke("tab " + spelling + " " + shlex.quote(selector) + (" cats" if spelling.startswith("type") else ""))
                self.assertEqual((status, err), (0, ""))
                self.assertEqual(self.request["arguments"].get("selector", self.request["arguments"].get("present")), selector)
        for flags in ("", "--by 0", "--edge left", "--edge top --by 10", "--selector a --edge bottom"):
            with patch("socket.socket.connect") as connect:
                self.assertEqual(self.invoke("tab scroll T " + flags)[0], 2)
                connect.assert_not_called()

    def test_append(self):
        self.serve(lambda _: {"result": {"success": True}})
        command = "tab type T '#q' hé --append"
        self.assertEqual(self.invoke(command)[0], 0)
        self.assertEqual(self.request["arguments"], dict(target_id="T", selector="#q", text="hé", append=True))
        self.serve(lambda _: {"error": {"code": "denied"}})
        self.assertIn("Developer", self.invoke(command)[2])
        for developer in (False, True):
            tool = next(t for t in commands.tools(True, developer=developer) if t["name"] == "type_text")
            self.assertEqual("append" in tool["inputSchema"]["properties"], developer)

    def test_sample_loss_is_visible(self):
        self.serve(lambda _: {"result": dict(messages=[], coverageMs=25000, overflow=3, incomplete=2)})
        status, _, err = self.invoke("tab console T --duration-ms 25000")
        self.assertEqual(status, 0)
        self.assertIn("3 overflow", err)
        self.assertIn("2 incomplete", err)

    def test_page_errors(self):
        for expression in ("(()=>{throw Error()})()", "Promise.reject(42)"):
            self.serve(lambda _: {"error": {"code": "page_error"}})
            status, out, err = self.invoke(f"tab evaluate T '{expression}' --json")
            self.assertEqual((status, out), (1, ""))
            self.assertIn("page", err.lower())
            self.assertNotIn(expression, err)
        self.serve(lambda _: {"error": {"code": "invalid_arguments"}})
        self.assertEqual(self.invoke("tab evaluate T x")[0], 2)

    def test_input_requires_explicit_build_and_catalog_enablement(self):
        for name in ("send_keys", "send_mouse"):
            self.assertFalse(commands.TABLE[name]["socket"])
            self.assertNotIn(name, {row["name"] for row in commands.tools(developer=True)})
        self.enable("send_keys", "send_mouse")
        for command, args in [("keys T Enter ArrowUp --shift", dict(keys=["Enter", "ArrowUp"], shift=True)),
                              ("mouse T click 0 49", dict(action="click", x=0, y=49))]:
            self.serve(lambda _: {"result": {"success": True}})
            self.assertEqual(self.invoke("tab " + command)[0], 0)
            self.assertEqual(self.request["arguments"], dict(target_id="T", **args))

    def test_gates(self):
        self.assertEqual({n for n, row in commands.TABLE.items() if row["socket"]}, (set(CASES) | SCRIPT_COMMANDS | {"update", "update_check", "update_restart", "update_status", "quit", "restart"}))
        self.assertEqual(set(CASES) | {"send_keys", "send_mouse"}, commands.TABLE.keys() - SCRIPT_COMMANDS - {"update", "update_check", "update_restart", "update_status", "quit", "restart"})
        self.assertIn("bookmarks", cli.build_parser().format_help())
        self.assertIn("downloads", cli.build_parser().format_help())
        self.disable("list_bookmarks", "list_downloads")
        self.assertNotIn("bookmarks", cli.build_parser().format_help())
        self.enable("list_bookmarks")
        self.assertIn("bookmarks", cli.build_parser().format_help())
        self.assertNotIn("downloads", cli.build_parser().format_help())

    def test_script_approval_arguments_reach_the_socket(self):
        for name in ("scripts_install", "scripts_uninstall"):
            args = {"stage": ".extension-0123456789ab", "generation": 9, "digest": "a" * 64}
            if name == "scripts_install":
                args["installing"] = "one"
            self.serve(lambda _: {"result": {"success": True, "approved": args["digest"]}})
            self.assertEqual(control.call(name, args, self.root)["approved"], args["digest"])
            self.assertEqual(self.request["arguments"], args)
            for change in ({"generation": 0}, {"digest": "short"}, {"stage": "x" * 24}):
                with self.assertRaises(control.ControlError):
                    control.call(name, {**args, **change}, self.root)

    def test_page_scripts_are_terminal_only(self):
        self.assertTrue(SCRIPT_COMMANDS.isdisjoint(tool["name"] for tool in commands.tools(True, developer=True)))
        for name in SCRIPT_COMMANDS:
            args = {"url": URL} if name == "scripts_test" else {}
            with self.subTest(name=name):
                self.serve(lambda _: {"result": {"success": True}})
                self.assertEqual(commands.TABLE[name]["cli"], name.replace("_", " "))
                self.assertEqual(control.call(name, args, self.root), {"success": True})
                self.assertEqual((self.request["command"], self.request["arguments"]), (name, args))
                with self.assertRaises(control.ControlError):
                    control.call(name, {"profile": "hidden"}, self.root)

    def test_catalog(self):
        self.enable(*CASES)
        self.assertIn("bookmarks", cli.build_parser().format_help())
        for name, (command, arguments) in CASES.items():
            result = fixture(commands.TABLE[name]["result"])
            for option in (" --json", ""):
                with self.subTest(command=command + option):
                    self.serve(lambda _: {"result": result})
                    status, out, err = self.invoke(command + option)
                    self.assertEqual((status, err), (0, ""))
                    self.assertEqual((self.request["command"], self.request["arguments"]), (name, arguments))
                    if option:
                        self.assertEqual(json.loads(out), result)
                    else:
                        plain = {
                            "power": "Solara  19 mW over 3 s\nApp  12 mW    Tabs  3 mW    Helpers  4 mW\nScreen not counted.\n2 blocked profiles",
                            "elements": "Untrusted page data\n@abc  button  Save  enabled",
                            "messages": "(none)",
                            "requests": "(none)",
                            "diagnostic": "Untrusted page data\nExample",
                            "evaluation": "4",
                            "url": URL,
                            "text": "cats",
                            "page": "cats",
                            "png": "iVBORw0KGgo=",
                            "pdf": "JVBERi0=",
                            "image": "Y2F0cw==",
                            "setting": '"dark"',
                            "settings": "theme  dark",
                            "receipt": ("Dry run:\n" if arguments.get("dry_run") else "") + "success  True",
                            "sidebar": "Profiles\n(none)\nWindows\n(none)\nTabs\n(none)\nGroups\n(none)\nFolders\n(none)\n2 blocked profiles",
                            "downloads": "A\n2 blocked profiles",
                        }
                        expected = plain.get(commands.TABLE[name]["result"], "A  Cats\n2 blocked profiles")
                        self.assertEqual(out, expected + "\n")
                        if "blockedProfiles" in result:
                            self.assertEqual(out.splitlines().count("2 blocked profiles"), 1)
                        if name == "bug":
                            self.assertEqual(out, URL + "\n")

    def test_aliases(self):
        self.enable("sidebar_edit", "open_tab")
        self.assertIn("edit", self.invoke("sidebar --help")[1])
        for command, arguments in [
            ("group create Cats --tabs A B", dict(operation="group.create", name="Cats", tabs=["A", "B"])),
            ("tab move A --to-profile P --apply", dict(operation="tab.move", id="A", toProfile="P", dry_run=False)),
            ("open", dict(background=True, focus=False)),
            ('open --search "cats & dogs" --profile P', dict(search="cats & dogs", profile="P", background=True, focus=False)),
            (f"open {URL} --activate", dict(url=URL, focus=True, background=False)),
        ]:
            self.serve(lambda _: {"result": {"success": True}})
            self.assertEqual(self.invoke(command)[0], 0)
            self.assertEqual(self.request["arguments"], arguments)

    def test_private_and_malformed_listing(self):
        self.enable("list_pins")
        self.assertIn("List pins", cli.build_parser().format_help())
        for extra in ({"blockedProfiles": True}, {"blockedNames": ["secret"]}, {"pins": [{"private": True, "name": "secret"}]}):
            self.serve(lambda _: {"result": fixture("pins") | extra})
            status, out, err = self.invoke("pins --json")
            self.assertEqual((status, out), (2, ""))
            self.assertNotIn("secret", err)

    def test_sidebar_parked_pins(self):
        pin = dict(profileId="default", url=URL, homeUrl=URL + "home", parked=True)
        result = fixture("sidebar") | {"parkedPins": [pin]}
        self.serve(lambda _: {"result": result})
        status, out, err = self.invoke("sidebar --json")
        self.assertEqual((status, err), (0, ""))
        self.assertEqual(json.loads(out), result)
        pin["private"] = True
        self.serve(lambda _: {"result": result})
        self.assertEqual(self.invoke("sidebar --json")[:2], (2, ""))

    def test_invalid_before_connect(self):
        self.enable(*CASES)
        self.assertIn("config", cli.build_parser().format_help())
        with patch("solara_cli.control.call") as call:
            for command in ("config set x NaN", "tab sleep-idle --minutes -1", "tab close-duplicates --apply --dry-run",
                            "open file:///tmp", f"open {URL} --focus --background", "tabs --awake --asleep",
                            "sidebar edit tab.move --id A", "bookmark add https://user@example.invalid/"):
                self.assertEqual(self.invoke(command)[0], 2, command)
            call.assert_not_called()

    def test_private_window_is_an_empty_act_request(self):
        row = commands.TABLE["new_window"]
        self.assertEqual(row["access"], "act")
        self.assertEqual(row["localArguments"], ["private"])
        tool = next(tool for tool in commands.tools(developer=True) if tool["name"] == "new_window")
        self.assertNotIn("private", tool["inputSchema"]["properties"])
        self.serve(lambda _: {"result": {"success": True}})
        status, out, err = self.invoke("window new --private --json")
        self.assertEqual((status, json.loads(out), err), (0, {"success": True}, ""))
        self.assertEqual(self.request["arguments"], {"private": True, "focus": False})
        with patch("socket.socket.connect") as connect:
            for suffix in ("--profile Work", "--search cats", URL, "--url " + URL):
                self.assertEqual(self.invoke("window new --private " + suffix)[0], 2)
            connect.assert_not_called()
        self.serve(lambda _: {"result": {"success": True, "id": "hidden"}})
        self.assertEqual(self.invoke("window new --private --json")[:2], (2, ""))

    def test_raycast_limits_sidebar_and_requires_review(self):
        with patch("solara_cli.control.call", side_effect=AssertionError):
            for action in ("folder rename F Name --apply", "tab pin T", "group create Name",
                           "group delete G --apply", "tab close-duplicates --apply", "tab sleep-idle --apply",
                           "download open /tmp/file", "download reveal D --path file"):
                with self.subTest(action=action):
                    self.assertEqual(self.invoke("--raycast " + action + " --json")[0], 2)

    def test_raycast_requires_its_socket(self):
        with patch("socket.socket.connect") as connect:
            self.assertEqual(self.invoke("--raycast tabs --json")[0], 2)
            connect.assert_not_called()
        self.enable("list_tabs")
        self.assertIn("Cannot reach Solara", self.invoke("--raycast tabs --json")[2])

    def test_independent_pin_gate(self):
        self.disable("pin_tab")
        self.enable("sidebar_edit")
        args = cli.build_parser().parse_args(["tab", "pin", "A"])
        self.assertIsNone(getattr(args, "control_command", None))

    def test_file_override(self):
        self.serve(lambda _: {"result": {"key": "appearance", "value": "dark", "source": "config.json"}})
        self.assertEqual(self.invoke("config get appearance"), (0, '"dark"  (config.json)\n', ""))

    def test_malformed_results(self):
        self.enable("read_tab", "config_get", "bug", "screenshot_tab")
        for command, result in [
            ("tab read T", {"text": "secret"}),
            ("config get theme", {"value": 1, "blockedName": "secret"}),
            ("bug --no-open", {"url": "javascript:secret"}),
            ("tab screenshot T", {"mimeType": "text/html", "data": "secret"}),
        ]:
            with self.subTest(command=command):
                self.serve(lambda _: {"result": result})
                status, out, err = self.invoke(command + " --json")
                self.assertEqual((status, out), (2, ""))
                self.assertNotIn("secret", err)

    def test_preview_and_download_text(self):
        self.enable("sleep_idle", "list_downloads")
        self.serve(lambda _: {"result": {"success": True, "ids": ["A"]}})
        self.assertIn("Dry run", self.invoke("tab sleep-idle")[1])
        self.serve(lambda _: {"result": {"downloads": [{"id": "D", "filename": "cats.pdf", "state": "running"}], "blockedProfiles": 1}})
        self.assertEqual(self.invoke("downloads")[1], "D  cats.pdf  running\n1 blocked profile\n")

    def test_socket_help_explains_destination_and_close_identifier(self):
        self.enable("open_tab", "close_tab", "bug")
        self.assertNotIn("requires an app change", self.invoke("open --help")[1])
        self.assertNotIn("TARGET_ID", self.invoke("tab close --help")[1])
        self.assertNotIn("Open a new GitHub issue", self.invoke("bug --help")[1])

    def test_raycast_cannot_request_owner_session(self):
        with patch("solara_cli.control.call") as execute:
            self.assertEqual(self.invoke("--raycast exec --json")[0], 2)
            execute.assert_not_called()
        self.enable("bug")
        with patch("solara_cli.control.call") as call:
            self.assertEqual(self.invoke("--raycast bug --json")[0], 2)
            call.assert_not_called()
