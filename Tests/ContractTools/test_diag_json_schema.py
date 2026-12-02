"""Validate the committed diagnostic-bundle JSON export against its schema (C3-26).

Tests/Fixtures/diag/bundle-v1.json is written by cyrinx_diag_bundle_to_json from
Tests/Fixtures/diag/bundle-v1.cxdiag, and CyrinxDiagJSONTests checks that the
library still produces exactly those bytes. This test checks the JSON against
docs/schemas/diagnostic-bundle-v1.schema.json with a small validator for the
keywords the schema uses (the virtual environment has no jsonschema package),
refuses a schema that uses any other keyword, and requires a set of broken
documents to fail, so a validator that accepted everything could not pass.
"""
import copy
import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCHEMA = ROOT / "docs/schemas/diagnostic-bundle-v1.schema.json"
EXPORT = ROOT / "Tests/Fixtures/diag/bundle-v1.json"
KEYWORDS = {"$schema", "$id", "title", "description", "$defs", "$ref", "type", "properties", "required",
            "additionalProperties", "items", "enum", "const", "pattern", "minimum", "maximum", "oneOf"}
TYPES = {"object": dict, "array": list, "string": str, "boolean": bool, "null": type(None)}


def is_type(value, name):
    if name == "integer":
        return isinstance(value, int) and not isinstance(value, bool)
    if name == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    return isinstance(value, TYPES[name])


def same(a, b):
    """JSON equality: true is not 1, and 1 is not 1.0's boolean."""
    if isinstance(a, bool) or isinstance(b, bool):
        return type(a) is type(b) and a == b
    return a == b


def refuse_constant(name):
    raise ValueError(f"bare {name} is not JSON")


def errors(value, schema, root, path="$"):
    """Every violation of `schema` by `value`, as messages."""
    if "$ref" in schema:
        node = root
        for part in schema["$ref"].lstrip("#/").split("/"):
            node = node[part]
        return errors(value, node, root, path)
    found = []
    if "type" in schema:
        names = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        if not any(is_type(value, n) for n in names):
            return [f"{path}: {value!r} is not {names}"]
    if "const" in schema and not same(value, schema["const"]):
        found.append(f"{path}: {value!r} is not {schema['const']!r}")
    if "enum" in schema and not any(same(value, item) for item in schema["enum"]):
        found.append(f"{path}: {value!r} is not one of {schema['enum']}")
    if "pattern" in schema and isinstance(value, str) and not re.search(schema["pattern"], value):
        found.append(f"{path}: {value!r} does not match {schema['pattern']}")
    if "minimum" in schema and is_type(value, "number") and value < schema["minimum"]:
        found.append(f"{path}: {value} is below {schema['minimum']}")
    if "maximum" in schema and is_type(value, "number") and value > schema["maximum"]:
        found.append(f"{path}: {value} is above {schema['maximum']}")
    if "oneOf" in schema:
        matching = [s for s in schema["oneOf"] if not errors(value, s, root, path)]
        if len(matching) != 1:
            found.append(f"{path}: matches {len(matching)} alternatives, not exactly one")
    if isinstance(value, dict):
        for key in schema.get("required", []):
            if key not in value:
                found.append(f"{path}: missing {key}")
        properties = schema.get("properties", {})
        for key, item in value.items():
            if key in properties:
                found += errors(item, properties[key], root, f"{path}.{key}")
            elif schema.get("additionalProperties") is False:
                found.append(f"{path}: unexpected {key}")
    if isinstance(value, list) and "items" in schema:
        for index, item in enumerate(value):
            found += errors(item, schema["items"], root, f"{path}[{index}]")
    return found


def keywords(node):
    """Every keyword used anywhere in the schema (property and definition names excluded)."""
    used = set()
    if isinstance(node, dict):
        for key, value in node.items():
            used.add(key)
            if key in ("properties", "$defs"):
                for item in value.values():
                    used |= keywords(item)
            elif key == "items":
                used |= keywords(value)
            elif key == "oneOf":
                for item in value:
                    used |= keywords(item)
    return used


class DiagnosticJSONSchemaTests(unittest.TestCase):
    def setUp(self):
        self.schema = json.loads(SCHEMA.read_text())
        self.export = json.loads(EXPORT.read_text(), parse_constant=refuse_constant)

    def test_schema_uses_only_keywords_this_validator_implements(self):
        self.assertEqual(keywords(self.schema) - KEYWORDS, set())

    def test_committed_export_is_valid(self):
        self.assertEqual(errors(self.export, self.schema, self.schema), [])
        kinds = {r["kind_name"] for s in self.export["sources"] for r in s["records"]}
        self.assertGreaterEqual(len(kinds), 10, "the fixture should hold most record kinds")

    def test_bare_nonfinite_tokens_are_refused(self):
        text = EXPORT.read_text().replace('"Infinity"', "Infinity", 1)
        self.assertNotEqual(text, EXPORT.read_text(), "the fixture has no Infinity to unquote")
        with self.assertRaises(ValueError):
            json.loads(text, parse_constant=refuse_constant)

    def test_broken_documents_are_refused(self):
        def broken(change):
            document = copy.deepcopy(self.export)
            change(document)
            return errors(document, self.schema, self.schema)

        record = lambda d, kind: next(r for s in d["sources"] for r in s["records"] if r["kind_name"] == kind)
        cases = {
            "missing manifest": lambda d: d.pop("manifest"),
            "wrong format": lambda d: d.update(format="other"),
            "later major": lambda d: d.update(format_major=2),
            "boolean major": lambda d: d.update(format_major=True),
            "short digest": lambda d: d.update(bundle_sha256="ab"),
            "extra top-level key": lambda d: d.update(payload="00"),
            "negative sequence": lambda d: d["sources"][0]["records"][0].update(sequence=-1),
            "payload bytes in a batch": lambda d: record(d, "batch")["fields"].update(payload="00ff"),
            "string where a number goes": lambda d: record(d, "gap")["fields"].update(start="40"),
            "wrong kind for its fields": lambda d: record(d, "note").update(kind=10),
            "unknown time domain name": lambda d: record(d, "gap").update(time_domain="wall_clock"),
            "odd hex": lambda d: record(d, "batch")["fields"].update(block_mask="abc"),
            "undecoded record without digest": lambda d: record(d, "gap").update(fields=None),
        }
        for name, change in cases.items():
            with self.subTest(name):
                self.assertNotEqual(broken(change), [], f"{name} was accepted")


if __name__ == "__main__":
    unittest.main()
