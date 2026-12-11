# ArkTrace task runner.
#
# Recipes wrap the scripts the repository already uses. They do not fetch
# dependencies, select a toolchain, or replace hack/ci_plan.sh.

set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

# List the recipes.
default:
    @just --list

# Run strict Swift style lint and static architecture/boundary lint.
lint:
    sh hack/lint_swift_format.sh
    python3 hack/verify_architecture_lint.py

# Format all Swift files in place according to .swift-format and re-verify.
format:
    sh hack/lint_swift_format.sh --fix

# Build the Swift package.
build-swift:
    sh hack/run-swiftpm.sh build

# Build the macOS app. The Xcode runner accepts no extra arguments.
build-app:
    sh hack/run-xcodebuild.sh

# Build the Swift package.
build: build-swift

# Test the Swift package. Pass an XCTest or Swift Testing filter.
test-swift filter="":
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -n "{{filter}}" ]]; then
        sh hack/run-swiftpm.sh test --filter "{{filter}}"
    else
        sh hack/run-swiftpm.sh test
    fi

# Run the default Swift test entry point.
test: test-swift

# Compile the package-external API baseline consumer.
api-baseline:
    sh hack/test_api_baseline.sh

# Run offline architecture, contract, and license checks.
contracts:
    python3 hack/verify_architecture_lint.py
    python3 hack/test_architecture_lint.py
    hack/verify_licenses.sh
    hack/verify_trace_streamer_lock.sh
    python3 hack/verify_arkdeck_contract.py --check
    python3 hack/verify_migration_contracts.py
    sh hack/test_ci_plan.sh

# Print the CI lane plan for commits since origin/main. This does not run the lanes.
ci-plan:
    #!/usr/bin/env bash
    set -euo pipefail
    base=$(git merge-base origin/main HEAD)
    git diff --name-only "$base" HEAD | sh hack/ci_plan.sh

# Run the planner's hermetic self-test.
planner-test:
    sh hack/test_ci_plan.sh
