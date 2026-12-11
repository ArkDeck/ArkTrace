# ArkTrace Agent Guide

帮助用户完成可验证的 ArkTrace 改动：定位实际问题，复用现有实现，通过编译、测试与自动化 Lint 验证结果，明确剩余限制。
本仓库不设文档审批或 SDD 流程；所有产品边界、模块依赖、代码风格与机器契约均以代码、测试和 `hack/` 下的自动化检查为准。

## 任务执行

- 结合用户请求和当前源码确定目标、范围与完成条件。已授权的检查、编辑和验证直接推进；普通实现作合理假设，不为每一步重复确认。
- 只有缺失信息会改变产品行为、外部兼容性、授权或不可逆操作时才提出具体问题；继续完成不依赖答案的工作。
- 先检查 `git status --short`，保留用户已有改动。独立只读检查可批量执行，有依赖的操作顺序执行。
- 将代码实现、回归测试、自动化 Lint 通过以及必要的指南同步作为同一任务完成。不为推测性边缘情况增加无证据复杂度。

## 代码与指南入口

| 涉及的工作 | 入口 |
|---|---|
| 平台、模块依赖与架构 Lint | [Package.swift](Package.swift)、`sources/`、[verify_architecture_lint.py](hack/verify_architecture_lint.py)、[DESIGN.md](docs/design/DESIGN.md) |
| Parser、SQLite、cache | `sources/ArkTraceCore/`、`sources/ArkTraceParser/`、`sources/ArkTraceStore/`、`sources/ArkTraceRuntime/`；[TRACE_STREAMER.md](docs/design/TRACE_STREAMER.md) |
| 包外消费与公开 API 基线 | `sources/ArkTraceAppSupport/`、`hack/api-baseline/`、[test_api_baseline.sh](hack/test_api_baseline.sh) |
| 机器契约与共享测试向量 | `api/`、[verify_migration_contracts.py](hack/verify_migration_contracts.py)、[verify_arkdeck_contract.py](hack/verify_arkdeck_contract.py) |
| CLI、查询、分析 | `sources/ArkTraceCLI/`、`sources/arktrace/`、`sources/ArkTraceAnalysis/`；[CLI.md](docs/guides/CLI.md) |
| Viewer、配色与本地化 | `apple/Apps/ArkTraceApp/`、`sources/ArkTraceAppSupport/`、`sources/ArkTraceRendering/`、[verify_palette.py](hack/verify_palette.py) |
| GUI 设备采集 | `sources/ArkTraceCapture/`、`apple/Apps/ArkTraceApp/Capture/`；[CAPTURE.md](docs/design/CAPTURE.md) |
| 分发与 ArkDeck 集成 | [ARKDECK_INTEGRATION.md](docs/guides/ARKDECK_INTEGRATION.md)、[CLI_DISTRIBUTION.md](docs/guides/CLI_DISTRIBUTION.md)、[APP_DISTRIBUTION.md](docs/guides/APP_DISTRIBUTION.md) |
| 构建、格式化与 CI 车道 | [.swift-format](.swift-format)、[lint_swift_format.sh](hack/lint_swift_format.sh)、[ci_plan.sh](hack/ci_plan.sh)、[ci.yml](.github/workflows/ci.yml) |

## 构建、Lint 与测试

当前基线为 macOS 26+、Apple silicon、Swift 6.4 / Swift language mode 6；CI 固定 Xcode 27.0（编译零警告）。
日常迭代在仓库根目录执行（也可用 `just` 对应 recipe）：

```sh
sh hack/lint_swift_format.sh                 # Swift 代码格式与语法规则严格检查（--fix 自动格式化）
python3 hack/verify_architecture_lint.py     # 模块依赖图、MainActor/网络/子进程/只读 DB/脱敏静态 Lint
sh hack/run-swiftpm.sh build                 # SwiftPM 构建（不要传 --package-path/--scratch-path/--cache-path）
sh hack/run-swiftpm.sh test --filter '<测试套件>'
sh hack/run-xcodebuild.sh                    # macOS App 构建
```

按改动运行适用检查：

- **所有 Swift 代码或 `Package.swift` 改动**：运行 `sh hack/lint_swift_format.sh`（或 `--fix`）、`python3 hack/verify_architecture_lint.py` 及相关测试套件。
- **公开 Swift API 或模块依赖边改动**：额外运行 `sh hack/test_api_baseline.sh`；影响 App 时运行 `sh hack/run-xcodebuild.sh`。
- **README 快捷键表**：以 `TraceShortcutCatalog` 为唯一事实源，同步中英文 README 并运行 `ShortcutCatalogTests`。
- **机器契约、配色、许可证、解析器锁、脚本或 CI**：运行 `just contracts`（或 `.github/workflows/ci.yml` 中 `contracts` 车道对应的 `hack/verify_*` 与 `hack/test_*`）以及 `sh hack/test_ci_plan.sh`。

`third_party/trace-streamer/macx/trace_streamer` 二进制不随 Git 提交；需要真实解析集成测试或 App 打包时按 [TRACE_STREAMER.md](docs/design/TRACE_STREAMER.md) 构建并校验。缺少必需二进制、真机或签名环境时，完成所有可运行检查并如实说明未验证项。

## Git 与交付

- 用户要求提交 PR 时，遵循 [agent-pr.yml](.github/workflows/agent-pr.yml)：推送 `agent/**` 分支，由 GitHub Actions 创建 PR 并更新完整标题与说明（改动内容、原因、已执行验证与未验证项）。
- 回复沿用用户语言，先给结论，再说明验证证据或限制。
