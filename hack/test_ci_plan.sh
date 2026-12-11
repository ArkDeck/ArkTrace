#!/bin/sh
# Unit tests for hack/ci_plan.sh. Hermetic: the planner reads paths from
# stdin, so every case is a here-doc — no git state involved.
set -eu

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
planner="$script_directory/ci_plan.sh"
failures=0

expect() {
    description=$1
    expected=$2
    input=$3
    actual=$(printf '%s\n' "$input" | sh "$planner")
    if [ "$actual" = "$expected" ]; then
        printf 'ci-plan: ok   %s\n' "$description"
    else
        printf 'ci-plan: FAIL %s\n  expected:\n%s\n  actual:\n%s\n' \
            "$description" "$expected" "$actual" >&2
        failures=$((failures + 1))
    fi
}

all_lanes='lane_swiftpm=true
lane_app=true
lane_contracts=true'

docs_only='lane_swiftpm=false
lane_app=false
lane_contracts=false'

expect "dependabot config skips every compile lane" "$docs_only" \
    '.github/dependabot.yml'

expect "docs-only change skips every compile lane" "$docs_only" \
    'docs/design/DESIGN.md
docs/guides/CLI.md'

expect "swift-format config or runner selects SwiftPM and app lanes" \
    'lane_swiftpm=true
lane_app=true
lane_contracts=false' \
    '.swift-format
hack/lint_swift_format.sh'

expect "api documentation skips every compile lane" "$docs_only" \
    'api/README.md'

expect "README change selects the SwiftPM lane (shortcut tables are asserted)" \
    'lane_swiftpm=true
lane_app=false
lane_contracts=false' \
    'README.md
README.zh-CN.md'

expect "app-linked source selects SwiftPM and app lanes" \
    'lane_swiftpm=true
lane_app=true
lane_contracts=false' \
    'sources/ArkTraceCore/Model/TraceModels.swift'

expect "test change selects only the SwiftPM lane" \
    'lane_swiftpm=true
lane_app=false
lane_contracts=false' \
    'test/swift/ArkTraceCoreTests/TraceTimeTests.swift'

expect "CLI-only source selects only the SwiftPM lane" \
    'lane_swiftpm=true
lane_app=false
lane_contracts=false' \
    'sources/ArkTraceCLI/CLIApplication.swift
sources/ArkTraceSignalShim/SignalShim.c
sources/arktrace/main.swift'

expect "new source module fails closed to every lane" "$all_lanes" \
    'sources/NewProductModule/Feature.swift'

expect "manifest change selects SwiftPM and app lanes" \
    'lane_swiftpm=true
lane_app=true
lane_contracts=false' \
    'Package.swift'

expect "app change selects app and contract lanes" \
    'lane_swiftpm=false
lane_app=true
lane_contracts=true' \
    'apple/Apps/ArkTraceApp/ArkTraceApp.swift
apple/ArkTrace.xcodeproj/project.pbxproj'

expect "product config selects every lane" "$all_lanes" \
    'apple/Config/ArkTraceProduct.xcconfig'

expect "script change selects the contract lane" \
    'lane_swiftpm=false
lane_app=false
lane_contracts=true' \
    'hack/verify_licenses.sh'

expect "license and third-party notices select the contract lane" \
    'lane_swiftpm=false
lane_app=false
lane_contracts=true' \
    'LICENSE
THIRD_PARTY_NOTICES.md'

expect "trace-streamer lock and licenses select the contract lane" \
    'lane_swiftpm=false
lane_app=false
lane_contracts=true' \
    'third_party/trace-streamer/macx/manifest.json
third_party/trace-streamer/license-inventory.json
third_party/trace-streamer/LICENSES/zlib-Zlib.txt'

expect "the palette table selects the contract lane too (verify_palette.py reads it)" \
    'lane_swiftpm=true
lane_app=true
lane_contracts=true' \
    'sources/ArkTraceRendering/TimelineColorPalette.swift'

expect "ArkDeck version sources also run the contract lane" \
    'lane_swiftpm=true
lane_app=true
lane_contracts=true' \
    'sources/ArkTraceParser/TraceStreamerProcessParser.swift
sources/ArkTraceStore/TraceSchemaAdapter.swift
sources/ArkTraceStore/TraceDatabaseStagingPreparer.swift'

expect "another rendering source keeps the compile lanes only" \
    'lane_swiftpm=true
lane_app=true
lane_contracts=false' \
    'sources/ArkTraceRendering/TimelineNSView.swift'

expect "API baseline change selects the SwiftPM lane" \
    'lane_swiftpm=true
lane_app=false
lane_contracts=false' \
    'hack/api-baseline/Sources/ArkTraceAPIBaseline/APIBaseline.swift'

expect "fixture change selects SwiftPM and contract lanes" \
    'lane_swiftpm=true
lane_app=false
lane_contracts=true' \
    'test/fixtures/traces/zlib.htrace'

expect "api contract and vector files select SwiftPM and contract lanes" \
    'lane_swiftpm=true
lane_app=false
lane_contracts=true' \
    'api/arkdeck-contract.json
api/time-range-vectors.json'

expect "contract and architecture verifier scripts select the contract lane" \
    'lane_swiftpm=false
lane_app=false
lane_contracts=true' \
    'hack/verify_arkdeck_contract.py
hack/verify_migration_contracts.py
hack/test_migration_contracts.py
hack/verify_architecture_lint.py
hack/test_architecture_lint.py'

expect "justfile selects the contract lane" \
    'lane_swiftpm=false
lane_app=false
lane_contracts=true' \
    'justfile'

expect "unrecognized docs path fails closed to every lane" "$all_lanes" \
    'docs/legacy/OLD_PROCESS.md'


expect "workflow change fails closed to every lane" "$all_lanes" \
    '.github/workflows/ci.yml'

expect "planner self-change fails closed to every lane" "$all_lanes" \
    'hack/ci_plan.sh'

expect "stable build runner change fails closed to every lane" "$all_lanes" \
    'hack/run-swiftpm.sh
hack/test_run_xcodebuild.py'

expect "unknown path fails closed to every lane" "$all_lanes" \
    'mystery/new-subsystem.c'

expect "removed legacy paths fail closed to every lane" "$all_lanes" \
    'tests/ArkTraceCoreTests/TraceTimeTests.swift'

expect "empty diff (unresolvable base) fails closed to every lane" \
    "$all_lanes" ''

expect "mixed docs and source keeps the compile lanes" \
    'lane_swiftpm=true
lane_app=true
lane_contracts=false' \
    'README.md
sources/ArkTraceCore/Model/TraceModels.swift'

if [ "$failures" -gt 0 ]; then
    printf 'ci-plan: %d failure(s)\n' "$failures" >&2
    exit 1
fi
printf 'ci-plan: all planner cases passed\n'
