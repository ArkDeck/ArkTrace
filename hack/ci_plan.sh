#!/bin/sh
# CI lane planner. Reads one changed path per line on stdin and prints the
# lane plan as KEY=true/false lines:
#
#   lane_swiftpm   - SwiftPM build + full test suite + skip audit
#   lane_app       - Xcode app-target build + bundle document-type checks
#   lane_contracts - offline release/contract gates (licenses, parser lock,
#                    ArkDeck/API contracts, palette, phase6 evidence,
#                    distribution and planner contracts)
#
# Fail-closed rules:
#   - an empty input selects every lane (an unknown diff is treated as "could
#     be anything", exactly like an unresolvable merge base);
#   - any path that matches no known rule selects every lane;
#   - workflow or planner changes select every lane.
#
# The mapping follows the actual target graph. Tests and CLI-only modules do
# not rebuild the GUI; modules linked by ArkTraceApp still select both compile
# lanes. Unknown source modules fail closed because their graph is not known.
set -eu

swiftpm=false
app=false
contracts=false
saw_any=false

select_all() {
    swiftpm=true
    app=true
    contracts=true
}

while IFS= read -r path; do
    [ -n "$path" ] || continue
    saw_any=true
    case "$path" in
        .github/dependabot.yml)
            # Dependabot configuration does not change product code.
            ;;
        .github/workflows/*|hack/ci_plan.sh|hack/test_ci_plan.sh|hack/run-swiftpm.sh|hack/test_run_swiftpm.py|hack/run-xcodebuild.sh|hack/test_run_xcodebuild.py)
            # The planner cannot prove anything about a change to itself.
            select_all
            ;;
        .swift-format|hack/lint_swift_format.sh)
            # Swift style configuration and runner must exercise the Xcode-pinned
            # swift-format lint step across SwiftPM and App sources.
            swiftpm=true
            app=true
            ;;
        justfile)
            contracts=true
            ;;
        api/*.md)
            ;;
        api/*)
            # Shared vectors and ArkDeck/index/metadata contracts feed both
            # Swift tests and offline contract checks.
            swiftpm=true
            contracts=true
            ;;
        Package.swift)
            swiftpm=true
            app=true
            ;;
        sources/ArkTraceRendering/TimelineColorPalette.swift)
            # The palette tables are also an offline contract:
            # hack/verify_palette.py reads this file and re-measures every
            # figure AT-RENDER-008 quotes, so an edit here has to run the
            # contract lane as well as both compile lanes.
            swiftpm=true
            app=true
            contracts=true
            ;;
        sources/ArkTraceParser/TraceStreamerProcessParser.swift|sources/ArkTraceStore/TraceSchemaAdapter.swift|sources/ArkTraceStore/TraceDatabaseStagingPreparer.swift)
            # Parser, schema, and index versions are exported for ArkDeck.
            swiftpm=true
            app=true
            contracts=true
            ;;
        sources/ArkTraceCore/*|sources/ArkTraceParser/*|sources/ArkTraceStore/*|sources/ArkTraceRuntime/*|sources/ArkTraceAnalysis/*|sources/ArkTraceRendering/*|sources/ArkTraceAppSupport/*|sources/ArkTraceCapture/*)
            # These modules are linked directly or transitively by ArkTraceApp.
            swiftpm=true
            app=true
            ;;
        sources/ArkTraceCLI/*|sources/ArkTraceSignalShim/*|sources/ArkTraceCLIResourceFixtures/*|sources/arktrace/*|test/swift/*)
            # Tests and command-line-only targets never feed the app binary.
            swiftpm=true
            ;;
        sources/*)
            # A newly added source target has unknown app reachability.
            select_all
            ;;
        hack/api-baseline/*|hack/test_api_baseline.sh)
            # The API baseline compiles against the package surface, so it
            # rides the SwiftPM lane rather than the offline contract lane.
            swiftpm=true
            ;;
        apple/Apps/*|apple/ArkTrace.xcodeproj/*)
            app=true
            contracts=true
            ;;
        apple/Config/*)
            # Product identity is mirrored into Swift constants (SwiftPM
            # tests), stamped into the app, and pinned by release contracts.
            select_all
            ;;
        test/fixtures/*)
            # Test fixtures feed SwiftPM tests; release evidence feeds gates.
            swiftpm=true
            contracts=true
            ;;
        LICENSE|THIRD_PARTY_NOTICES.md|hack/*|third_party/*)
            contracts=true
            ;;
        README.md|README.zh-CN.md)
            # `ShortcutCatalogTests` generates the shortcut tables in both
            # READMEs from `TraceShortcutCatalog` and fails on drift. Skipping
            # the SwiftPM lane for a README-only edit would skip exactly the
            # change that assertion exists to catch.
            swiftpm=true
            ;;
        docs/design/DESIGN.md|docs/design/CAPTURE.md|docs/design/TRACE_STREAMER.md|docs/guides/*|docs/README.md|AGENTS.md|CHANGELOG.md|CODE_OF_CONDUCT.md|CONTRIBUTING.md|SECURITY.md|.gitignore)
            # Retained design/guide and root markdown docs request no compile
            # lane on their own (architecture lint still runs unconditionally
            # in the plan job).
            ;;
        *)
            # Unknown path: fail closed.
            select_all
            ;;
    esac
done

if [ "$saw_any" = false ]; then
    select_all
fi

printf 'lane_swiftpm=%s\n' "$swiftpm"
printf 'lane_app=%s\n' "$app"
printf 'lane_contracts=%s\n' "$contracts"
