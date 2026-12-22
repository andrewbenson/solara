import json
import math
from copy import deepcopy
from importlib.resources import files


def load_table():
    rows = json.loads(files("solara_cli").joinpath("commands.json").read_text(encoding="utf-8"))
    table = {row["name"]: row for row in rows}
    if len(table) != len(rows):
        raise ValueError("Duplicate control command")
    return table


TABLE = load_table()


def tools(allow_actions=False, *, legacy=False):
    visible = {"read", "act"} if allow_actions else {"read"}
    definitions = []
    for name, row in TABLE.items():
        if row.get("ownerOnly") or row["access"] not in visible or (legacy and not row.get("legacy")):
            continue
        tool = deepcopy({key: row[key] for key in ("name", "title", "description", "inputSchema", "annotations")})
        if "outputSchema" in row:
            tool["outputSchema"] = deepcopy(row["outputSchema"])
        if legacy and "legacyArguments" in row:
            schema = tool["inputSchema"]
            if name == "open_tab":
                schema["required"] = ["url"]
                tool["description"] = "Open an HTTP(S) URL in a background tab."
            schema["properties"] = {key: schema["properties"][key] for key in row["legacyArguments"]}
        definitions.append(tool)
    return definitions


def validate(value, definition):
    kind = definition["type"]
    valid = {
        "object": lambda: isinstance(value, dict),
        "string": lambda: isinstance(value, str),
        "boolean": lambda: type(value) is bool,
        "integer": lambda: type(value) is int,
        "number": lambda: type(value) is int or (type(value) is float and math.isfinite(value)),
        "array": lambda: isinstance(value, list),
    }[kind]()
    if not valid:
        raise ValueError(f"Expected {kind} argument")
    if kind == "object":
        if set(value) - set(definition["properties"]) or set(definition.get("required", [])) - set(value):
            raise ValueError("Missing or unexpected tool argument")
        for key, item in value.items():
            validate(item, definition["properties"][key])
    if kind in ("string", "array"):
        lower = definition.get("minLength" if kind == "string" else "minItems", 0)
        upper = definition.get("maxLength" if kind == "string" else "maxItems", 65536)
        if not lower <= len(value) <= upper:
            raise ValueError("Argument exceeds its size limit")
    if kind == "array":
        for item in value:
            validate(item, definition["items"])
    if kind in ("number", "integer"):
        if value < definition.get("minimum", -math.inf) or value > definition.get("maximum", math.inf) or value <= definition.get("exclusiveMinimum", -math.inf):
            raise ValueError("Numeric argument is outside its limit")
    if "enum" in definition and value not in definition["enum"]:
        raise ValueError("Unknown operation")
