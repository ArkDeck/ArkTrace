#!/usr/bin/env python3
"""Unit tests for hack/verify_architecture_lint.py."""

from __future__ import annotations

import pathlib
import tempfile
import unittest

import verify_architecture_lint as lint


VALID_PACKAGE_SWIFT = """// swift-tools-version: 6.3
import PackageDescription

let firstPartySwiftSettings: [SwiftSetting] = [
    .strictMemorySafety()
]

let package = Package(
    name: "ArkTrace",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "ArkTraceCore", path: "sources/ArkTraceCore", swiftSettings: firstPartySwiftSettings),
        .target(
            name: "ArkTraceParser",
            dependencies: ["ArkTraceCore"],
            path: "sources/ArkTraceParser",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceStore",
            dependencies: ["ArkTraceCore"],
            path: "sources/ArkTraceStore",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceRuntime",
            dependencies: ["ArkTraceCore", "ArkTraceParser", "ArkTraceStore"],
            path: "sources/ArkTraceRuntime",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceAnalysis",
            dependencies: ["ArkTraceCore"],
            path: "sources/ArkTraceAnalysis",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceRendering",
            dependencies: ["ArkTraceCore"],
            path: "sources/ArkTraceRendering",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceAppSupport",
            dependencies: ["ArkTraceCore", "ArkTraceParser", "ArkTraceRuntime", "ArkTraceAnalysis", "ArkTraceRendering"],
            path: "sources/ArkTraceAppSupport",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceCapture",
            path: "sources/ArkTraceCapture",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceSignalShim",
            path: "sources/ArkTraceSignalShim"
        ),
        .target(
            name: "ArkTraceCLI",
            dependencies: ["ArkTraceCore", "ArkTraceParser", "ArkTraceStore", "ArkTraceRuntime", "ArkTraceAnalysis", "ArkTraceSignalShim"],
            path: "sources/ArkTraceCLI",
            swiftSettings: firstPartySwiftSettings
        ),
        .target(
            name: "ArkTraceCLIResourceFixtures",
            path: "sources/ArkTraceCLIResourceFixtures"
        ),
        .executableTarget(
            name: "arktrace",
            dependencies: ["ArkTraceCLI"],
            path: "sources/arktrace",
            swiftSettings: firstPartySwiftSettings
        ),
        .testTarget(name: "ArkTraceCaptureTests", dependencies: ["ArkTraceCapture"], path: "test/swift/ArkTraceCaptureTests"),
    ],
    swiftLanguageModes: [.v6]
)
"""


class ArchitectureLintTests(unittest.TestCase):
    def make_repo(self) -> pathlib.Path:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = pathlib.Path(tmp.name)
        (root / "Package.swift").write_text(VALID_PACKAGE_SWIFT, encoding="utf-8")
        (root / "sources/ArkTraceCore").mkdir(parents=True)
        (root / "sources/ArkTraceCore/Core.swift").write_text(
            "import Foundation\npublic struct Sample: Sendable {}\n", encoding="utf-8"
        )
        (root / "sources/ArkTraceParser").mkdir(parents=True)
        (root / "sources/ArkTraceParser/TraceStreamerProcessParser.swift").write_text(
            'import Foundation\nfunc run(u: URL) { let p = Process(); p.executableURL = u; p.arguments = ["-nm"] }\n',
            encoding="utf-8",
        )
        (root / "sources/ArkTraceStore").mkdir(parents=True)
        (root / "sources/ArkTraceStore/TraceDatabase.swift").write_text(
            "import SQLite3\nfinal class TraceDatabase {}\n", encoding="utf-8"
        )
        (root / "sources/ArkTraceStore/TraceDatabaseStagingPreparer.swift").write_text(
            "import Foundation\nfunc stage() { _ = (readOnly: false) }\n", encoding="utf-8"
        )
        (root / "apple/ArkTrace.xcodeproj").mkdir(parents=True)
        (root / "apple/ArkTrace.xcodeproj/project.pbxproj").write_text(
            "SWIFT_WARNINGS_AS_ERRORS_GROUPS = DeprecatedDeclaration;\n", encoding="utf-8"
        )
        return root

    def test_clean_synthetic_repository_passes(self) -> None:
        root = self.make_repo()
        self.assertEqual(lint.verify_repository(root), [])

    def test_rejects_resurrected_openspec_or_specification_doc(self) -> None:
        root = self.make_repo()
        (root / "openspec").mkdir()
        (root / "README.md").write_text("See docs/design/SPECIFICATION.md\n", encoding="utf-8")
        errors = lint.verify_repository(root)
        self.assertTrue(any("openspec:" in e for e in errors))
        self.assertTrue(any("SPECIFICATION.md" in e for e in errors))

    def test_rejects_capture_leak_and_missing_strict_memory_safety(self) -> None:
        root = self.make_repo()
        manifest = VALID_PACKAGE_SWIFT.replace(
            'dependencies: ["ArkTraceCore"],\n            path: "sources/ArkTraceAnalysis"',
            'dependencies: ["ArkTraceCore", "ArkTraceCapture"],\n            path: "sources/ArkTraceAnalysis"',
        ).replace(
            'path: "sources/ArkTraceCore", swiftSettings: firstPartySwiftSettings',
            'path: "sources/ArkTraceCore"',
        )
        (root / "Package.swift").write_text(manifest, encoding="utf-8")
        errors = lint.verify_repository(root)
        self.assertTrue(any("quarantined ArkTraceCapture" in e for e in errors))
        self.assertTrue(any("firstPartySwiftSettings" in e for e in errors))

    def test_rejects_ui_network_sqlite_and_mainactor_in_engine(self) -> None:
        root = self.make_repo()
        (root / "sources/ArkTraceCore/Bad.swift").write_text(
            "import AppKit\nimport SQLite3\n@MainActor final class Bad { let s = URLSession.shared }\n",
            encoding="utf-8",
        )
        errors = lint.verify_repository(root)
        self.assertTrue(any("UI framework" in e for e in errors))
        self.assertTrue(any("SQLite3 access" in e for e in errors))
        self.assertTrue(any("MainActor" in e for e in errors))
        self.assertTrue(any("URLSession" in e for e in errors))

    def test_rejects_unauthorized_process_shell_and_path_lookup(self) -> None:
        root = self.make_repo()
        (root / "sources/ArkTraceCore/Spawn.swift").write_text(
            'import Foundation\nfunc bad() { let p = Process(); p.launchPath = "/bin/sh" }\n',
            encoding="utf-8",
        )
        (root / "sources/ArkTraceParser/TraceStreamerProcessParser.swift").write_text(
            'import Foundation\nlet p = ProcessInfo.processInfo.environment["PATH"]\n',
            encoding="utf-8",
        )
        errors = lint.verify_repository(root)
        self.assertTrue(any("child process execution" in e for e in errors))
        self.assertTrue(any("launchPath" in e for e in errors))
        self.assertTrue(any("shell invocation" in e for e in errors))
        self.assertTrue(any("search PATH" in e for e in errors))
        self.assertTrue(any("'-nm'" in e for e in errors))

    def test_rejects_writable_ready_db_consumer_hardcode_and_home_path(self) -> None:
        root = self.make_repo()
        (root / "sources/ArkTraceStore/SQLiteTraceRepository.swift").write_text(
            'let db = open(readOnly: false)\nlet id = "dev.arkdeck.arktrace"\n',
            encoding="utf-8",
        )
        (root / "api").mkdir()
        (root / "api/sample.json").write_text('{"path": "/Users/alice/trace.htrace"}\n', encoding="utf-8")
        errors = lint.verify_repository(root)
        self.assertTrue(any("readOnly: false" in e for e in errors))
        self.assertTrue(any("product identity" in e for e in errors))
        self.assertTrue(any("unredacted host path" in e for e in errors))


if __name__ == "__main__":
    unittest.main()
