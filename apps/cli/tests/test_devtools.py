from solara_cli import adapters, commands, control
from test_control import Peer


def sample(**rows):
    for index, item in enumerate(next(iter(rows.values())), 1):
        item["sequence"] = index
    return dict(rows, coverageMs=1000, overflow=0, incomplete=0)


class PageTools(Peer):
    def test_caps_and_body_options(self):
        def visible(**options):
            return {item["name"]: item for item in commands.tools(**options)}

        read = visible()
        act = visible(allow_actions=True)
        developer = visible(developer=True)
        self.assertEqual(developer.keys() - act.keys(), {"performance", "page_memory", "heap_snapshot", "cpu_profile", "audit_page", "evaluate", "emulate", "capture_page", "capture_element", "print_pdf"})
        self.assertTrue({"console", "network", "list_elements"} <= read.keys())
        self.assertTrue({"back_tab", "forward_tab", "check_box", "uncheck_box", "scroll_page", "select_option"} <= act.keys() - read.keys())
        self.assertNotIn("probe_element", developer)
        self.assertNotIn("upload", developer)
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
            ("console", {"duration_ms": 25001}),
            ("network", {"duration_ms": 25001}),
            ("emulate", {"width": 320, "height": 480, "duration_ms": 10001}),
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
            self.serve(lambda _: {"result": sample(requests=[item])})
            with self.assertRaises(control.ControlError) as error:
                control.call("network", {"target_id": "T"}, self.root)
            self.assertEqual(error.exception.code, "protocol")

    def test_body_request_and_denied_call(self):
        item = dict(method="POST", url="https://example.invalid/", resourceType="Fetch", startMs=2,
                    responseHeaders=[dict(name="Cookie", value="[redacted]")], requestBody='{"count":1}')
        self.serve(lambda _: {"result": sample(requests=[item])})
        args = dict(target_id="T", include_bodies=True)
        self.assertEqual(control.call("network", args, self.root), sample(requests=[item]))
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
        self.serve(lambda _: {"result": sample(requests=rows)})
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
        self.serve(lambda _: {"result": sample(messages=[row])})
        self.assertEqual(control.call("console", {"target_id": "T"}, self.root)["messages"], [row])
        with self.assertRaises(ValueError):
            commands.validate(sample(messages=[dict(level="log", args=["a" * 4097])]),
                              commands.TABLE["console"]["outputSchema"])
        with self.assertRaises(ValueError):
            commands.validate({"success": True, "value": "private"}, commands.TABLE["fill_form"]["outputSchema"])

    def test_sample_metadata_must_match(self):
        row = dict(level="log", args=["one"], sequence=1)
        for rows, coverage in [([row], 999), ([row, row], 1000), ([dict(row, sequence=2)], 1000)]:
            self.serve(lambda _: {"result": dict(messages=rows, coverageMs=coverage, overflow=0, incomplete=0)})
            with self.assertRaises(control.ControlError) as error:
                control.call("console", dict(target_id="T"), self.root)
            self.assertEqual(error.exception.code, "protocol")

    def test_developer_artifacts_and_input(self):
        for name in ("capture_page", "capture_element", "print_pdf", "send_keys", "send_mouse"):
            self.assertEqual(commands.required_access(commands.TABLE[name], {}), "developer")
        for name, args in [
            ("capture_page", {"scale": 10}), ("capture_element", {"selector": ""}),
            ("print_pdf", {"first": 0}), ("print_pdf", {"last": 21}),
            ("print_pdf", {"first": 8, "last": 7}), ("print_pdf", {"path": "/tmp/x"}),
            ("send_keys", {"keys": ["Meta"]}), ("send_keys", {"keys": ["Enter"] * 9}),
            ("send_mouse", {"action": "press", "x": 1, "y": 2}),
        ]:
            with self.subTest(name=name), self.assertRaises(control.ControlError) as error:
                control.call(name, dict(target_id="T", **args), self.root)
            self.assertEqual(error.exception.code, "invalid_arguments")
        for data in ("", "JVBERi0!", "iVBORw0KGgo=", "JVBERi0" + "A" * 2796197):
            self.serve(lambda _: {"result": dict(mimeType="application/pdf", data=data)})
            with self.assertRaises(control.ControlError) as error:
                control.call("print_pdf", dict(target_id="T"), self.root)
            self.assertEqual(error.exception.code, "protocol")

    def test_closed_feature_set(self):
        self.assertTrue({"key_tab", "mouse_tab", "pdf_tab"}.isdisjoint(commands.TABLE))
        for option, value in [("selector", "#q"), ("full_page", True)]:
            with self.assertRaises(control.ControlError) as error:
                control.call("screenshot_tab", {"id": "T", option: value}, self.root)
            self.assertEqual(error.exception.code, "invalid_arguments")

    def test_sample_coverage(self):
        for name, field in [("network", "requests"), ("console", "messages")]:
            for duration in (100, 10000, 10001, 25000):
                self.serve(lambda _: {"result": dict(sample(**{field: []}), coverageMs=duration)})
                self.assertEqual(control.call(name, dict(target_id="T", duration_ms=duration), self.root)["coverageMs"], duration)
            args = dict(target_id="T", duration_ms=25000)
            valid = dict(sample(**{field: []}), coverageMs=25000, overflow=12, incomplete=1)
            self.serve(lambda _: {"result": valid})
            self.assertEqual(control.call(name, args, self.root), valid)
            for key in ("overflow", "incomplete", "coverageMs"):
                with self.assertRaises(ValueError):
                    commands.validate(dict(valid, **{key: -1}), commands.TABLE[name]["outputSchema"])

    def test_utf8_limits(self):
        schema = commands.TABLE["evaluate"]["inputSchema"]
        commands.validate(dict(target_id="T", expression="é" * 8192), schema)
        with self.assertRaises(ValueError):
            commands.validate(dict(target_id="T", expression="é" * 8193), schema)
        schema = commands.TABLE["console"]["outputSchema"]
        full = ["é" * 2048] * 8
        commands.validate(sample(messages=[dict(level="log", args=full)]), schema)
        for args in (full + ["a"], ["é" * 2049]):
            with self.assertRaises(ValueError):
                commands.validate(sample(messages=[dict(level="log", args=args)]), schema)
