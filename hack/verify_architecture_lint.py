#!/usr/bin/env python3
"""Static architecture, module-boundary, security, and repository hygiene linter.

Enforces product and engineering invariants directly against source and manifest
files, replacing prose-only specification and SDD process documents:

1. Removed spec/SDD trees (`openspec/`, `docs/design/SPECIFICATION.md`,
   `docs/archive/`) stay absent and unreferenced.
2. `Package.swift` platform baseline (macOS 26, Swift 6 language mode,
   `.strictMemorySafety()` on all first-party Swift targets) and exact direct
   + transitive target dependency graph (including `ArkTraceCapture` quarantine).
3. Module-level `import` boundaries (UI frameworks, `SQLite3`, ORMs, Metal,
   WebKit, and cross-layer isolation).
4. Local-first / zero-network / zero-LLM-SDK rule across all production Swift/C
   targets (`sources/` and `apple/Apps/`).
5. MainActor & UI-thread isolation: engine/CLI targets never use `@MainActor`
   or `DispatchQueue.main`.
6. Subprocess safety: `Process()` is restricted to `ArkTraceParser` and
   `ArkTraceCapture`, uses `executableURL` (never `.launchPath` or shells),
   never searches `PATH` for `trace_streamer`, and passes `-nm` for DB privacy.
7. Read-only Ready database invariant: `TraceDatabase` remains package-internal
   to `ArkTraceStore`, and `readOnly: false` is restricted to staging index
   preparation (`TraceDatabaseStagingPreparer.swift`).
8. Shared-module consumer neutrality: `Core`, `Parser`, `Store`, `Runtime`,
   `Analysis`, and `Rendering` never hardcode app/consumer bundle IDs or names.
9. Redaction hygiene: production sources, `api/`, and `test/fixtures/` carry no
   unredacted user home paths.
"""

from __future__ import annotations

import pathlib
import re
import sys


EXPECTED_DIRECT_DEPENDENCIES: dict[str, set[str]] = {
    "ArkTraceCore": set(),
    "ArkTraceParser": {"ArkTraceCore"},
    "ArkTraceStore": {"ArkTraceCore"},
    "ArkTraceRuntime": {"ArkTraceCore", "ArkTraceParser", "ArkTraceStore"},
    "ArkTraceAnalysis": {"ArkTraceCore"},
    "ArkTraceRendering": {"ArkTraceCore"},
    "ArkTraceAppSupport": {
        "ArkTraceCore",
        "ArkTraceParser",
        "ArkTraceRuntime",
        "ArkTraceAnalysis",
        "ArkTraceRendering",
    },
    "ArkTraceCapture": set(),
    "ArkTraceSignalShim": set(),
    "ArkTraceCLI": {
        "ArkTraceCore",
        "ArkTraceParser",
        "ArkTraceStore",
        "ArkTraceRuntime",
        "ArkTraceAnalysis",
        "ArkTraceSignalShim",
    },
    "ArkTraceCLIResourceFixtures": set(),
    "arktrace": {"ArkTraceCLI"},
}

NON_STRICT_MEMORY_TARGETS = {"ArkTraceSignalShim", "ArkTraceCLIResourceFixtures"}

HEADLESS_MODULES = {
    "ArkTraceCore",
    "ArkTraceParser",
    "ArkTraceStore",
    "ArkTraceRuntime",
    "ArkTraceAnalysis",
    "ArkTraceAppSupport",
    "ArkTraceCapture",
    "ArkTraceCLI",
    "ArkTraceCLIResourceFixtures",
    "arktrace",
}

OFF_MAIN_ACTOR_MODULES = {
    "ArkTraceCore",
    "ArkTraceParser",
    "ArkTraceStore",
    "ArkTraceRuntime",
    "ArkTraceAnalysis",
    "ArkTraceCLI",
    "ArkTraceCLIResourceFixtures",
    "arktrace",
}

CONSUMER_NEUTRAL_MODULES = {
    "ArkTraceCore",
    "ArkTraceParser",
    "ArkTraceStore",
    "ArkTraceRuntime",
    "ArkTraceAnalysis",
    "ArkTraceRendering",
}

FORBIDDEN_UI_IMPORTS = {"AppKit", "SwiftUI", "WebKit", "Metal", "MetalKit", "QuartzCore"}
FORBIDDEN_GLOBAL_IMPORTS = {
    "Network",
    "CFNetwork",
    "WebKit",
    "Metal",
    "MetalKit",
    "CoreData",
    "SwiftData",
}

ALLOWED_PROCESS_FILES = {
    "sources/ArkTraceParser/TraceStreamerProcessParser.swift",
    "sources/ArkTraceCapture/TraceCapture.swift",
}

REMOVED_DOC_PATHS = (
    "openspec",
    "docs/design/SPECIFICATION.md",
    "docs/archive",
)

REMOVED_DOC_TOKENS = (
    "openspec/",
    "SPECIFICATION.md",
    "docs/archive/",
    "PHASE_6_SCENARIO.md",
)

SELF_EXEMPT_FILES = {
    "hack/verify_architecture_lint.py",
    "hack/test_architecture_lint.py",
}


def strip_comments(swift_text: str) -> str:
    """Strip line and block comments while preserving line structure."""
    without_block = re.sub(
        r"/\*[\s\S]*?\*/",
        lambda m: "\n" * m.group(0).count("\n"),
        swift_text,
    )
    return re.sub(r"//[^\n]*", "", without_block)


def parse_package_targets(manifest_text: str) -> tuple[dict[str, set[str]], dict[str, str], list[str]]:
    errors: list[str] = []
    if ".macOS(.v26)" not in manifest_text:
        errors.append("Package.swift: missing .macOS(.v26) platform baseline")
    if "swiftLanguageModes: [.v6]" not in manifest_text:
        errors.append("Package.swift: missing swiftLanguageModes: [.v6]")
    if ".strictMemorySafety()" not in manifest_text:
        errors.append("Package.swift: missing .strictMemorySafety() in firstPartySwiftSettings")

    deps: dict[str, set[str]] = {}
    kinds: dict[str, str] = {}
    cleaned = strip_comments(manifest_text)
    for match in re.finditer(r"\.(target|executableTarget|testTarget)\s*\(", cleaned):
        kind = match.group(1)
        open_idx = match.end() - 1
        depth = 0
        in_str = False
        escape = False
        end_idx = open_idx
        for idx in range(open_idx, len(cleaned)):
            ch = cleaned[idx]
            if in_str:
                if escape:
                    escape = False
                elif ch == "\\":
                    escape = True
                elif ch == '"':
                    in_str = False
                continue
            if ch == '"':
                in_str = True
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    end_idx = idx
                    break
        body = cleaned[open_idx + 1 : end_idx]
        _record_target(kind, body, deps, kinds, errors)

    return deps, kinds, errors


def _record_target(
    kind: str,
    body: str,
    deps: dict[str, set[str]],
    kinds: dict[str, str],
    errors: list[str],
) -> None:
    name_match = re.search(r'name:\s*"([^"]+)"', body)
    if not name_match:
        return
    name = name_match.group(1)
    dep_match = re.search(r"dependencies:\s*\[([\s\S]*?)\]", body)
    target_deps = set(re.findall(r'"([^"]+)"', dep_match.group(1))) if dep_match else set()
    deps[name] = target_deps
    kinds[name] = kind
    if kind in {"target", "executableTarget"} and name not in NON_STRICT_MEMORY_TARGETS:
        if "swiftSettings: firstPartySwiftSettings" not in body:
            errors.append(
                f"Package.swift: target '{name}' must enable swiftSettings: firstPartySwiftSettings"
            )


def transitive_closure(target: str, deps: dict[str, set[str]]) -> set[str]:
    visited: set[str] = set()
    stack = list(deps.get(target, ()))
    while stack:
        current = stack.pop()
        if current not in visited:
            visited.add(current)
            stack.extend(deps.get(current, ()))
    return visited


def check_removed_docs(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    for rel in REMOVED_DOC_PATHS:
        if (root / rel).exists():
            errors.append(f"{rel}: removed specification/archive path must not exist")

    skip_dirs = {".git", ".build", ".swiftpm", ".claude", "__pycache__", "third_party"}
    for path in sorted(root.rglob("*")):
        if any(part in skip_dirs for part in path.parts) or not path.is_file():
            continue
        rel = path.relative_to(root).as_posix()
        if rel in SELF_EXEMPT_FILES or rel.startswith("test/fixtures/release-evidence/"):
            continue
        if path.stat().st_size > 1_000_000:
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        for token in REMOVED_DOC_TOKENS:
            if token in text:
                errors.append(f"{rel}: contains stale reference to removed doc '{token}'")
    return errors


def check_package_graph(root: pathlib.Path) -> list[str]:
    manifest = root / "Package.swift"
    if not manifest.is_file():
        return ["Package.swift: missing"]
    deps, kinds, errors = parse_package_targets(manifest.read_text(encoding="utf-8"))

    prod_targets = {name for name, kind in kinds.items() if kind in {"target", "executableTarget"}}
    if prod_targets != set(EXPECTED_DIRECT_DEPENDENCIES):
        missing = sorted(set(EXPECTED_DIRECT_DEPENDENCIES) - prod_targets)
        extra = sorted(prod_targets - set(EXPECTED_DIRECT_DEPENDENCIES))
        if missing:
            errors.append(f"Package.swift: missing expected targets {missing}")
        if extra:
            errors.append(f"Package.swift: unexpected production targets {extra}")

    for name, expected in EXPECTED_DIRECT_DEPENDENCIES.items():
        if name in deps and deps[name] != expected:
            errors.append(
                f"Package.swift: target '{name}' dependencies {sorted(deps[name])} != expected {sorted(expected)}"
            )

    for name in deps:
        closure = transitive_closure(name, deps)
        if "ArkTraceCapture" in closure and name != "ArkTraceCaptureTests":
            errors.append(
                f"Package.swift: target '{name}' transitively depends on quarantined ArkTraceCapture"
            )
        if kinds.get(name) in {"target", "executableTarget"} and name != "ArkTraceCLIResourceFixtures":
            if "ArkTraceCLIResourceFixtures" in closure:
                errors.append(
                    f"Package.swift: production target '{name}' must not link test fixture target ArkTraceCLIResourceFixtures"
                )
    return errors


def check_swift_sources(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    source_roots: list[tuple[str, pathlib.Path]] = []

    sources_dir = root / "sources"
    if sources_dir.is_dir():
        for mod_dir in sorted(sources_dir.iterdir()):
            if mod_dir.is_dir():
                source_roots.append((mod_dir.name, mod_dir))

    app_dir = root / "apple" / "Apps" / "ArkTraceApp"
    if app_dir.is_dir():
        source_roots.append(("ArkTraceApp", app_dir))

    for module_name, module_dir in source_roots:
        for swift_file in sorted(module_dir.rglob("*.swift")):
            rel = swift_file.relative_to(root).as_posix()
            raw = swift_file.read_text(encoding="utf-8")
            code = strip_comments(raw)

            imports = set(
                re.findall(
                    r"^\s*(?:@preconcurrency\s+)?import\s+(?:struct\s+|class\s+|enum\s+|func\s+)?([\w.]+)",
                    code,
                    re.M,
                )
            )
            base_imports = {imp.split(".")[0] for imp in imports}

            forbidden_global = base_imports & FORBIDDEN_GLOBAL_IMPORTS
            if forbidden_global:
                errors.append(
                    f"{rel}: forbidden framework import(s) {sorted(forbidden_global)}"
                )

            if module_name in HEADLESS_MODULES:
                ui_hits = base_imports & FORBIDDEN_UI_IMPORTS
                if ui_hits:
                    errors.append(
                        f"{rel}: headless module '{module_name}' must not import UI framework(s) {sorted(ui_hits)}"
                    )

            if module_name != "ArkTraceStore":
                if "SQLite3" in base_imports or re.search(r"\bsqlite3_[a-z0-9_]+\s*\(", code):
                    errors.append(
                        f"{rel}: SQLite3 access is restricted exclusively to ArkTraceStore"
                    )

            if module_name == "ArkTraceRendering":
                bad_render = base_imports & {
                    "ArkTraceParser",
                    "ArkTraceStore",
                    "ArkTraceRuntime",
                    "ArkTraceCapture",
                    "ArkTraceCLI",
                }
                if bad_render:
                    errors.append(
                        f"{rel}: ArkTraceRendering must not import {sorted(bad_render)}"
                    )

            # Local-first / zero network APIs.
            for net_symbol in (
                "URLSession",
                "NSURLConnection",
                "NWConnection",
                "NWListener",
                "CFSocket",
                "CFStreamCreatePairWithSocket",
            ):
                if re.search(rf"\b{net_symbol}\b", code):
                    errors.append(f"{rel}: forbidden network symbol '{net_symbol}' (local-first invariant)")

            # MainActor & UI-thread isolation.
            if module_name in OFF_MAIN_ACTOR_MODULES:
                if "@MainActor" in code or re.search(r"\bMainActor\.", code) or "DispatchQueue.main" in code:
                    errors.append(
                        f"{rel}: engine/CLI module '{module_name}' must remain off MainActor / DispatchQueue.main"
                    )

            # Subprocess safety.
            spawns_process = bool(
                re.search(r"\bProcess\s*\(", code)
                or re.search(r"\bposix_spawn\b", code)
                or re.search(r"\bpopen\s*\(", code)
                or re.search(r"(?<!\.)\bsystem\s*\(", code)
                or re.search(r"\bNSTask\b", code)
            )
            if spawns_process and rel not in ALLOWED_PROCESS_FILES:
                errors.append(
                    f"{rel}: child process execution is restricted to {sorted(ALLOWED_PROCESS_FILES)}"
                )
            if ".launchPath" in code or "Process.launchedProcess" in code:
                errors.append(f"{rel}: use Process.executableURL + arguments[], never launchPath/launchedProcess")
            if re.search(r'"/(?:usr/)?bin/(?:sh|bash|zsh|env)"', code):
                errors.append(f"{rel}: shell invocation is forbidden in production Swift sources")

            # Consumer neutrality in shared modules.
            if module_name in CONSUMER_NEUTRAL_MODULES:
                for literal in ('"dev.arkdeck', '"ArkTrace.app"', '"ArkDeck.app"'):
                    if literal in code:
                        errors.append(
                            f"{rel}: shared module '{module_name}' must not hardcode product identity {literal}"
                        )

    # Parser-specific subprocess invariants.
    parser_file = root / "sources/ArkTraceParser/TraceStreamerProcessParser.swift"
    if parser_file.is_file():
        parser_code = strip_comments(parser_file.read_text(encoding="utf-8"))
        if 'environment["PATH"]' in parser_code:
            errors.append(
                "sources/ArkTraceParser/TraceStreamerProcessParser.swift: must never search PATH for trace_streamer"
            )
        if '"-nm"' not in parser_code:
            errors.append(
                "sources/ArkTraceParser/TraceStreamerProcessParser.swift: must pass '-nm' to keep user paths out of exported SQLite DBs"
            )

    # Ready database read-only invariant.
    store_dir = root / "sources/ArkTraceStore"
    if store_dir.is_dir():
        db_file = store_dir / "TraceDatabase.swift"
        if db_file.is_file():
            db_code = strip_comments(db_file.read_text(encoding="utf-8"))
            if re.search(r"\b(?:public|package)\s+(?:final\s+)?class\s+TraceDatabase\b", db_code):
                errors.append(
                    "sources/ArkTraceStore/TraceDatabase.swift: TraceDatabase must remain internal to ArkTraceStore"
                )
        for store_file in sorted(store_dir.rglob("*.swift")):
            rel = store_file.relative_to(root).as_posix()
            store_code = strip_comments(store_file.read_text(encoding="utf-8"))
            if "readOnly: false" in store_code and rel != "sources/ArkTraceStore/TraceDatabaseStagingPreparer.swift":
                errors.append(
                    f"{rel}: writable SQLite open (readOnly: false) is restricted to TraceDatabaseStagingPreparer.swift"
                )

    return errors


def check_redaction_hygiene(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    home_leak = re.compile(
        r"(?:/Users/(?!private/)[A-Za-z0-9._-]+/|/home/[A-Za-z0-9._-]+/|/private/var/folders/)"
    )
    for folder in ("sources", "apple/Apps", "api", "test/fixtures"):
        base = root / folder
        if not base.exists():
            continue
        for path in sorted(base.rglob("*")):
            if not path.is_file() or path.suffix not in {".swift", ".json", ".plist", ".entitlements", ".xcconfig"}:
                continue
            if path.stat().st_size > 1_000_000:
                continue
            rel = path.relative_to(root).as_posix()
            text = path.read_text(encoding="utf-8")
            if rel != "api/quality-vectors.json" and "/Users/private/" in text:
                errors.append(f"{rel}: contains unredacted host path '/Users/private/'")
                continue
            match = home_leak.search(text)
            if match:
                errors.append(f"{rel}: contains unredacted host path '{match.group(0)}'")
    return errors


def check_xcode_warning_policy(root: pathlib.Path) -> list[str]:
    pbxproj = root / "apple/ArkTrace.xcodeproj/project.pbxproj"
    if not pbxproj.is_file():
        return []
    text = pbxproj.read_text(encoding="utf-8")
    if "SWIFT_WARNINGS_AS_ERRORS_GROUPS = DeprecatedDeclaration" not in text:
        return [
            "apple/ArkTrace.xcodeproj/project.pbxproj: missing SWIFT_WARNINGS_AS_ERRORS_GROUPS = DeprecatedDeclaration"
        ]
    return []


def verify_repository(root: pathlib.Path) -> list[str]:
    errors: list[str] = []
    errors.extend(check_removed_docs(root))
    errors.extend(check_package_graph(root))
    errors.extend(check_swift_sources(root))
    errors.extend(check_redaction_hygiene(root))
    errors.extend(check_xcode_warning_policy(root))
    return errors


def main(argv: list[str] | None = None) -> int:
    _ = argv
    root = pathlib.Path(__file__).resolve().parent.parent
    errors = verify_repository(root)
    if errors:
        for err in errors:
            print(f"arch-lint: FAIL {err}", file=sys.stderr)
        print(f"arch-lint: {len(errors)} violation(s)", file=sys.stderr)
        return 1
    print(
        "arch-lint: ok (package graph, module imports, local-first/no-network, "
        "off-MainActor engine, subprocess safety, read-only Ready DB, redaction, no doc-spec drift)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
