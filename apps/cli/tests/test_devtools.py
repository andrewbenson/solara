from solara_cli import adapters, commands, control
from test_control import Peer


class PageTools(Peer):
    def test_caps_and_body_options(self):
        def visible(**options):
            return {item["name"]: item for item in commands.tools(**options)}

        read = visible()
        act = visible(allow_actions=True)
        developer = visible(developer=True)
        self.assertEqual(developer.keys() - act.keys(), {"evaluate", "emulate"})
        self.assertTrue({"console", "network"} <= read.keys())
        self.assertTrue({"click", "type_text", "fill_form"} <= act.keys() - read.keys())
        self.assertFalse({"exec", "bug", "config_set"} & developer.keys())
        for tools in (read, act):
            self.assertNotIn("include_bodies", tools["network"]["inputSchema"]["properties"])
            for field in ("requestBody", "responseBody", "requestHeaders", "responseHeaders"):
                self.assertNotIn(field, str(tools["network"]["outputSchema"]))
        self.assertIn("include_bodies", developer["network"]["inputSchema"]["properties"])
        row = commands.TABLE["network"]
        self.assertEqual(commands.required_access(row, {}), "read")
        self.assertEqual(commands.required_access(row, {"include_bodies": True}), "developer")

    def test_no_raw_protocol_or_bad_inputs(self):
        for name, values in [
            ("click", {"selector": "x", "sessionId": "s"}),
            ("type_text", {"selector": "", "text": "a"}),
            ("fill_form", {"fields": [{"selector": "x", "value": "", "read": True}]}),
            ("fill_form", {"fields": []}),
            ("console", {"duration_ms": 10001}),
            ("network", {"include_bodies": 1}),
            ("evaluate", {"expression": "1", "contextId": 1}),
            ("emulate", {"width": True, "height": 100}),
        ]:
            with self.subTest(name=name), self.assertRaises(ValueError):
                commands.validate(dict(target_id="T", **values), commands.TABLE[name]["inputSchema"])

    def test_unexpected_network_data_fails_closed(self):
        for update in [dict(headers={}), dict(url="https://u:p@example.invalid/?key=x"),
                       dict(url="https://example.invalid/#token"), dict(responseBody="{}"),
                       dict(requestHeaders=[]), dict(responseHeaders=[]),
                       dict(url="https://example.invalid/p?x=raw")]:
            item = dict(dict(method="GET", url="https://example.invalid/", resourceType="Fetch", startMs=1), **update)
            self.serve(lambda _: {"result": {"requests": [item]}})
            with self.assertRaises(control.ControlError) as error:
                control.call("network", {"target_id": "T"}, self.root)
            self.assertEqual(error.exception.code, "protocol")

    def test_body_request_and_denied_call(self):
        item = dict(method="POST", url="https://example.invalid/", resourceType="Fetch", startMs=2,
                    responseHeaders=[dict(name="Cookie", value="[redacted]")], requestBody='{"count":1}')
        self.serve(lambda _: {"result": {"requests": [item]}})
        args = dict(target_id="T", include_bodies=True)
        self.assertEqual(control.call("network", args, self.root), {"requests": [item]})
        self.assertEqual(self.request["arguments"], args)
        self.serve(lambda _: {"error": {"code": "denied"}})
        with self.assertRaises(control.ControlError) as error:
            control.call("evaluate", dict(target_id="T", expression="2+2"), self.root)
        self.assertEqual(error.exception.code, "denied")

    def test_redirect_rows_preserve_names_and_timing(self):
        rows = [dict(method="GET", url="https://example.invalid/a?x=[redacted]&x=[redacted]",
                     resourceType="Fetch", startMs=1, durationMs=3.5, status=302, size=20),
                dict(method="GET", url="https://example.invalid/b/[redacted]",
                     resourceType="Fetch", startMs=4.5, status=200)]
        self.serve(lambda _: {"result": {"requests": rows}})
        self.assertEqual(control.call("network", {"target_id": "T"}, self.root)["requests"], rows)

    def test_busy_and_large_results_keep_their_error_codes(self):
        for code in ("busy", "too_large"):
            self.serve(lambda _, reason=code: {"error": {"code": reason}})
            with self.assertRaises(control.ControlError) as error:
                control.call("evaluate", dict(target_id="T", expression="1"), self.root)
            self.assertEqual(error.exception.code, code)
        self.assertIn("DevTools", control.PROTOCOL["errors"]["busy"])

    def test_json_evaluation(self):
        args = dict(target_id="T", expression="Promise.resolve({items: [true, null]})")
        for value in ({"items": [True, None]}, False, None, 3.75, ["text"]):
            self.serve(lambda _: {"result": {"value": value}})
            result = control.call("evaluate", args, self.root)
            self.assertEqual(result["value"], value)
            self.assertIsInstance(adapters.format_result("evaluation", result, None), str)
        schema = commands.TABLE["evaluate"]["outputSchema"]
        commands.validate({"value": "é" * 131071}, schema)
        with self.assertRaises(ValueError):
            commands.validate({"value": "é" * 131072}, schema)

    def test_console_previews_and_write_only_forms(self):
        row = dict(level="log", args=["42", "[element]", "true", "hello"])
        self.serve(lambda _: {"result": {"messages": [row]}})
        self.assertEqual(control.call("console", {"target_id": "T"}, self.root)["messages"], [row])
        with self.assertRaises(ValueError):
            commands.validate({"messages": [dict(level="log", args=["a" * 4097])]},
                              commands.TABLE["console"]["outputSchema"])
        with self.assertRaises(ValueError):
            commands.validate({"success": True, "value": "private"}, commands.TABLE["fill_form"]["outputSchema"])

    def test_utf8_limits(self):
        schema = commands.TABLE["evaluate"]["inputSchema"]
        commands.validate(dict(target_id="T", expression="é" * 8192), schema)
        with self.assertRaises(ValueError):
            commands.validate(dict(target_id="T", expression="é" * 8193), schema)
        schema = commands.TABLE["console"]["outputSchema"]
        full = ["é" * 2048] * 8
        commands.validate(dict(messages=[dict(level="log", args=full)]), schema)
        for args in (full + ["a"], ["é" * 2049]):
            with self.assertRaises(ValueError):
                commands.validate(dict(messages=[dict(level="log", args=args)]), schema)
