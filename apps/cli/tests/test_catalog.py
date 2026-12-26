import re
import subprocess
import unittest
from pathlib import Path

from solara_cli import commands


class Catalog(unittest.TestCase):
    def test_surface(self):
        rows = commands.TABLE
        self.assertEqual(len(rows), len({row["name"] for row in rows.values()}))
        self.assertEqual(len(rows), len({row["cli"] for row in rows.values()}))
        expected = """
            power list_tabs list_windows list_profiles list_sidebar find search_history list_pins
            read_tab screenshot_tab current_url current_text open_tab navigate_tab activate_tab
            close_tab reload_tab duplicate_tab mute_tab sleep_tab close_duplicates sleep_idle
            sidebar_edit delete_group new_window close_window move_tab switch_profile
            list_bookmarks add_bookmark remove_bookmark pin_tab unpin_tab list_downloads
            cancel_download config_get config_list config_set bug
        """
        self.assertLessEqual(set(expected.split()), rows.keys())
        for row in rows.values():
            with self.subTest(row=row["name"]):
                if row["name"] == "scripts_uninstall":
                    self.assertEqual(row["access"], "off")
                else:
                    self.assertIn(row["access"], ("read", "act", "developer"))
                self.assertEqual(row["annotations"]["readOnlyHint"], row["access"] == "read")
                self.assertEqual(row["title"], row["annotations"]["title"])
                schema = row["inputSchema"]
                self.assertFalse(schema["additionalProperties"])
                self.assertLessEqual(set(schema["required"]), schema["properties"].keys())
                self.assertTrue(row["result"])

    def test_owner_requirements_are_separate_from_levels(self):
        rows = commands.TABLE
        self.assertEqual({name: row["access"] for name, row in rows.items() if row.get("ownerOnly")},
                         {"scripts_test": "developer", "scripts_install": "developer", "scripts_uninstall": "off", "scripts_list": "read",
                          "config_get": "read", "config_list": "read", "config_set": "act", "bug": "read", "update_check": "read", "update": "act", "update_restart": "act", "update_status": "read", "quit": "act", "restart": "act"})
        self.assertNotIn("exec", rows)

    def test_download_tools_by_access(self):
        for actions, developer in [(False, False), (True, False), (True, True)]:
            names = {tool["name"] for tool in commands.tools(actions, developer=developer)}
            self.assertNotIn("open_download", names)
            self.assertEqual("reveal_download" in names, actions)

    def test_visibility(self):
        tools = {tool["name"]: tool for tool in commands.tools(True)}
        self.assertFalse({"start", "quit", "stop", "restart"} & {tool["name"] for tool in commands.tools(developer=True)})
        reads = {tool["name"] for tool in commands.tools(False)}
        self.assertTrue({"current_url", "current_text", "list_profiles"} <= reads)
        self.assertFalse({"exec", "config_get", "config_list", "config_set", "bug"} & tools.keys())
        self.assertNotIn("open_tab", reads)
        self.assertFalse(tools["open_tab"]["annotations"]["destructiveHint"])
        self.assertTrue(tools["delete_group"]["annotations"]["destructiveHint"])
        self.assertNotIn("group.delete", tools["sidebar_edit"]["inputSchema"]["properties"]["operation"]["enum"])
        self.assertTrue(tools["delete_folder"]["annotations"]["destructiveHint"])
        self.assertNotIn("folder.delete", tools["sidebar_edit"]["inputSchema"]["properties"]["operation"]["enum"])

    def test_mcp_page_catalog_matches_app_and_engine(self):
        root = Path(__file__).resolve().parents[3]
        swift = root / "native/SolaraKit"
        handlers = (swift / "Sources/SolaraUI/Services/ControlHandlers.swift").read_text()
        cases = handlers.split("var pageTool: Bool {")[1].split(": true")[0]
        page_tools = set(re.findall(r"\.(\w+)", cases))
        catalog = {key for key, row in commands.TABLE.items() if "target_id" in row["inputSchema"]["properties"]}
        self.assertEqual(page_tools, catalog)
        policy = (root / "engine/chromium/src/chrome/browser/solara/ac_agent_policy.cc").read_text()
        allows = policy.split("bool AgentAllows(")[1].split("\n}")[0]
        self.assertEqual(set(re.findall(r'command == "(\w+)"', allows)), catalog - {"wait_tab"} | {"probe_element", "protected_viewport"})
        tests = (swift / "Tests/SolaraUITests/MCPTests.swift").read_text()
        for level, options in [("read", {}), ("act", {"allow_actions": True}), ("developer", {"developer": True})]:
            tools = commands.tools(**options)
            self.assertIn(f'{level}["tools"]?.array?.count == {len(tools)})', tests)
            self.assertNotIn("protected_viewport", {tool["name"] for tool in tools})
            self.assertNotIn("probe_element", {tool["name"] for tool in tools})

    def test_page_expression(self):
        subprocess.run(["node", "--test", str(Path(__file__).with_name("page-elements.mjs"))],
                       check=True, timeout=30, stdout=subprocess.DEVNULL)
