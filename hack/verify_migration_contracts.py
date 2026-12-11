#!/usr/bin/env python3
"""Verify api/ machine contracts and shared vectors against Swift sources."""
import hashlib
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parent.parent


def main():
    import verify_architecture_lint
    import verify_arkdeck_contract
    assert verify_architecture_lint.main([]) == 0, "architecture lint failed"
    verify_arkdeck_contract.main(["--check"])

    source = (ROOT / "sources/ArkTraceCore/Model/TraceModels.swift").read_text(encoding="utf-8")
    scope_block = source.split("machineAllowed: Set<String> = [", 1)[1].split("\n    ]", 1)[0]
    scopes = sorted(re.findall(r'"([^"\n]+)"', scope_block))
    assert scopes == json.loads((ROOT / "api/quality-scopes.json").read_text(encoding="utf-8")), "quality scope drift"

    index = json.loads((ROOT / "api/machine-fixtures-index.json").read_text(encoding="utf-8"))
    assert index["version"] == 1
    fixtures = {p.relative_to(ROOT).as_posix() for p in (ROOT / index["sourceDirectory"]).glob("*.json")}
    assert fixtures == {entry["path"] for entry in index["fixtures"]}, "machine fixture set drift"
    for entry in index["fixtures"]:
        data = (ROOT / entry["path"]).read_bytes()
        assert hashlib.sha256(data).hexdigest() == entry["sha256"], entry["path"]
        assert json.loads(data)["schemaVersion"] == "1.0", entry["path"]

    for name in ["time-range-vectors.json", "quality-vectors.json", "cache-lease-vectors.json"]:
        corpus = json.loads((ROOT / "api" / name).read_text(encoding="utf-8"))
        assert corpus["version"] == 1 and corpus["vectors"]
        ids = [vector["id"] for vector in corpus["vectors"]]
        assert len(ids) == len(set(ids)), f"duplicate vector in {name}"

    protocol = json.loads((ROOT / "api/cache-lease-vectors.json").read_text(encoding="utf-8"))["protocol"]
    assert protocol["macOS"] == {
        "primitive": "flock",
        "shared": "LOCK_SH",
        "exclusive": "LOCK_EX",
        "nonblocking": "LOCK_NB",
    }
    assert protocol["lockOrder"] == ["keyLock", "exclusiveEntryLease", "ownerLock"]

    definitions = json.loads((ROOT / "api/index-definitions.json").read_text(encoding="utf-8"))
    assert definitions["version"] == 1 and definitions["indexSchemaVersion"] == 4
    preparer = (ROOT / "sources/ArkTraceStore/TraceDatabaseStagingPreparer.swift").read_text(encoding="utf-8")
    block = preparer.split("private static let indexes = [", 1)[1].split("\n    ]", 1)[0]
    frozen = []
    for definition in re.findall(r"IndexDefinition\((.*?)\n        \)", block, re.S):
        def string_field(name):
            return re.search(rf'{name}: "([^"\n]+)"', definition)[1]

        def bool_field(name, default=None):
            match = re.search(rf"{name}: (true|false)", definition)
            assert match or default is not None, f"missing {name}"
            return match[1] == "true" if match else default

        frozen.append({
            "name": string_field("name"), "table": string_field("table"),
            "columns": re.findall(r'"([^"\n]+)"', re.search(r"columns: \[(.*?)\]", definition, re.S)[1]),
            "bootstrap": bool_field("bootstrapForValidation"),
            "required": bool_field("requiredForReady"),
            "unique": bool_field("unique", False), "partial": bool_field("partial", False),
        })
    assert len(frozen) == 28 and definitions["definitions"] == frozen, "Swift index definition drift"
    assert len({d["name"] for d in frozen}) == 28

    benchmark = (ROOT / "hack/benchmark_phase3.sh").read_text(encoding="utf-8")

    def shell_json_array(name):
        match = re.search(rf"^{name}='(\[[\s\S]*?\])'", benchmark, re.M)
        assert match, f"benchmark is missing {name}"
        return json.loads(match.group(1))

    permitted = shell_json_array("permitted_index_names")
    required = shell_json_array("required_index_names")
    medium_indexes = shell_json_array("medium_index_names")
    defined_names = [item["name"] for item in frozen]
    assert set(permitted) == set(defined_names), "benchmark index allowlist drifted from index definitions"
    assert len(permitted) == len(set(permitted))
    assert set(required) <= set(defined_names)
    assert set(medium_indexes) <= set(defined_names)
    assert medium_indexes == [
        "arktrace_v4_args_argset_id_values",
        "arktrace_v4_args_argset_values",
        "arktrace_v4_data_dict_id_data",
        "arktrace_v4_data_type_id_desc",
    ], "medium benchmark must require the schema-4 optional indexes"
    assert "length <= 72" in benchmark, "benchmark metric cap drifted"

    metadata = json.loads((ROOT / "api/ready-metadata.json").read_text(encoding="utf-8"))
    runtime = (ROOT / "sources/ArkTraceRuntime/TraceCache.swift").read_text(encoding="utf-8")
    keys = runtime.split("private enum CodingKeys: String, CodingKey, CaseIterable {", 1)[1].split("\n    }", 1)[0]
    expected = {key.strip() for line in keys.splitlines() if "case " in line for key in line.split("case ", 1)[1].split(",")}
    assert set(metadata) == expected and metadata["formatVersion"] == 1, "metadata root fields drift"
    parser = source.split("public struct TraceParserIdentity", 1)[1].split("/// Capability", 1)[0]
    assert set(metadata["parser"]) == set(re.findall(r"public let (\w+):", parser)), "parser identity fields drift"
    parser_api = (ROOT / "sources/ArkTraceCore/Parser/TraceParser.swift").read_text(encoding="utf-8")
    preparation = parser_api.split("package struct TraceDatabasePreparationResult", 1)[1].split("package struct TraceDatabaseMetadataSidecar", 1)[0]
    assert set(metadata["databasePreparation"]) == set(re.findall(r"public let (\w+):", preparation)), "preparation metadata fields drift"
    assert len((ROOT / "api/ready-metadata.json").read_bytes()) <= 16384
    print(f"api contracts: {len(fixtures)} Machine JSON fixtures; {len(scopes)} closed scopes; {len(frozen)} index definitions; {len(expected)} Ready metadata fields")


if __name__ == "__main__":
    main()
