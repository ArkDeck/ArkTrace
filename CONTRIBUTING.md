# Contributing to ArkTrace

Thanks for helping improve ArkTrace. Day-to-day agent and maintainer execution notes live in [AGENTS.md](AGENTS.md). Architecture is described in [docs/design/DESIGN.md](docs/design/DESIGN.md), and the CLI contract is in [docs/guides/CLI.md](docs/guides/CLI.md).

ArkTrace has no prose specification workflow or document gate: architectural boundaries, module isolation, formatting, public API stability, and machine JSON contracts are enforced directly by compiler settings, unit tests, and static linters under `hack/`.

Please read the [Code of Conduct](CODE_OF_CONDUCT.md) before participating.

## Setup

You need the tools listed in [README.md](README.md#requirements):

- an Apple silicon Mac running macOS 26 or later, with Xcode 27.0 (Swift 6.4), for the app, the Swift package, and `xcrun swift-format`
- an OpenHarmony `hdc` executable only when capturing from a device in the GUI app

The root [`justfile`](justfile) wraps the existing commands without adding a second build system. Run `just` to list recipes.

## Build, lint, and test

From the repository root:

```bash
just lint           # Xcode swift-format strict lint + static architecture/boundary lint
just format         # Format Swift sources in place with .swift-format
just build-swift    # Swift package
just build-app      # macOS app
just test-swift     # Swift package tests
just api-baseline   # Out-of-package public API check
just contracts      # Offline architecture, license, parser lock, palette, and API contract gates
just ci-plan        # Print the path-aware CI lane plan
```

Equivalent commands without `just`:

```bash
sh hack/lint_swift_format.sh
sh hack/lint_swift_format.sh --fix
python3 hack/verify_architecture_lint.py
sh hack/run-swiftpm.sh build
sh hack/run-swiftpm.sh test --filter '<suite>'
sh hack/run-xcodebuild.sh
sh hack/test_api_baseline.sh
```

The build runners manage a stable source mirror and cache; do not pass `--package-path`, `--scratch-path`, or `--cache-path` to `hack/run-swiftpm.sh`. GitHub `CI required` is the complete merge gate.

## Pull requests

1. Branch from the latest `main`. Use an `agent/<short-topic>` branch for agent-drafted work (`agent/**`).
2. Keep the branch independent and rebase onto `main` when `main` moves.
3. Push the branch. [`.github/workflows/agent-pr.yml`](.github/workflows/agent-pr.yml) opens the pull request as `github-actions[bot]` for `agent/**` branches.
4. Write the title and body in English using [`.github/PULL_REQUEST_TEMPLATE.md`](.github/PULL_REQUEST_TEMPLATE.md): state what changed, why, and how you verified it.
5. `CI required` must be green and a human CODEOWNER review ([`.github/CODEOWNERS`](.github/CODEOWNERS)) is required before rebase merge.

## Secrets and trace data

Do not commit device serial numbers, account names, machine names, home directory paths, signing keys, or raw traces containing private data (`hack/verify_architecture_lint.py` and offline gates reject unredacted host paths).

Report vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## License

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE).
