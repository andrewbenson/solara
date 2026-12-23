import unittest

from solara_cli import commands, mcp_tools


class Catalog(unittest.TestCase):
    def test_surface(self):
        rows = commands.TABLE
        self.assertEqual(len(rows), len({row["name"] for row in rows.values()}))
        self.assertEqual(len(rows), len({row["cli"] for row in rows.values()}))
        expected = """
            list_tabs list_windows list_profiles list_sidebar find search_history list_pins
            read_tab screenshot_tab current_url current_text open_tab navigate_tab activate_tab
            close_tab reload_tab duplicate_tab mute_tab sleep_tab close_duplicates sleep_idle
            sidebar_edit delete_group new_window close_window move_tab switch_profile
            list_bookmarks add_bookmark remove_bookmark pin_tab unpin_tab list_downloads
            cancel_download config_get config_list config_set bug exec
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
                          "config_get": "read", "config_list": "read", "config_set": "act", "bug": "read", "exec": "act", "update_check": "read", "update": "act", "update_restart": "act", "update_status": "read", "quit": "act", "restart": "act"})
        self.assertEqual({name for name, row in rows.items() if row.get("requiresExec")}, {"exec"})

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
        legacy = mcp_tools.tools(True)
        self.assertEqual(len(legacy), 11)
        self.assertTrue(tools["delete_folder"]["annotations"]["destructiveHint"])
        self.assertNotIn("folder.delete", tools["sidebar_edit"]["inputSchema"]["properties"]["operation"]["enum"])
        for tool in legacy:
            full = tools[tool["name"]]
            self.assertEqual(tool["annotations"], full["annotations"])
            for key, schema in tool["inputSchema"]["properties"].items():
                self.assertEqual(schema, full["inputSchema"]["properties"][key])
        self.assertEqual(next(t for t in legacy if t["name"] == "open_tab")["inputSchema"]["required"], ["url"])
        self.assertEqual(next(t for t in legacy if t["name"] == "open_tab")["inputSchema"]["properties"].keys(), {"url"})
