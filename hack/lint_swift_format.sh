#!/bin/sh
# Runs Xcode's built-in swift-format linter across every Swift target in the
# repository using `.swift-format` (zero third-party dependencies).
#
# Usage:
#   sh hack/lint_swift_format.sh          # strict lint check (CI mode)
#   sh hack/lint_swift_format.sh --fix    # format in place, then re-verify
set -eu

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
repository_root=$(CDPATH= cd -- "$script_directory/.." && pwd -P)
config="$repository_root/.swift-format"

if [ ! -f "$config" ]; then
    echo "swift-format: missing configuration at $config" >&2
    exit 1
fi

if ! xcrun --find swift-format >/dev/null 2>&1; then
    echo "swift-format: xcrun could not locate swift-format in the active Xcode toolchain" >&2
    exit 1
fi

mode="${1:-lint}"
cd "$repository_root"

set -- \
    Package.swift \
    sources \
    apple/Apps \
    test/swift \
    hack/api-baseline/Sources

case "$mode" in
    lint|--check)
        xcrun swift-format lint \
            --strict \
            --parallel \
            --recursive \
            --configuration "$config" \
            "$@"
        echo "swift-format: ok"
        ;;
    --fix|format)
        xcrun swift-format format \
            --in-place \
            --parallel \
            --recursive \
            --configuration "$config" \
            "$@"
        xcrun swift-format lint \
            --strict \
            --parallel \
            --recursive \
            --configuration "$config" \
            "$@"
        echo "swift-format: formatted and verified"
        ;;
    *)
        echo "usage: sh hack/lint_swift_format.sh [lint|--check|--fix|format]" >&2
        exit 2
        ;;
esac
