# Spec Delta

> Change: CHG-2026-002-macos-pure-swift-convergence
> Target capability: `openspec/specs/product-boundaries/spec.md`

## MODIFIED Requirements

### Requirement: REQ-SYS-002 Shared implementation

细则：AT-SYS-002、AT-SYS-006。

App、CLI 与 ArkDeck 消费方 SHALL 共享纯 Swift 的 Core、Runtime、Store 与 Analysis。任一产品面 SHALL NOT 另行实现 parser、SQL 语义或 analysis formula。共享模块 SHALL NOT 硬编码消费方的 bundle identity、cache root、preferences key、backup root 或 bundle 内 parser 位置；这些值 SHALL 由产品组合根通过固定 `TraceProductConfiguration` 注入，且 SHALL NOT 由一次 trace 请求覆盖。

#### Scenario: AC-SYS-002-01 产品面不复制解析

- GIVEN 同一个 trace 分别由 App 与 CLI 打开
- WHEN 两者都完成解析并查询 summary
- THEN 两者使用同一纯 Swift parser adapter、schema 与 analysis 实现
- AND 共享模块没有读取某一种产品的 bundle 路径

#### Scenario: AC-SYS-002-02 消费产品保留固定纯 Swift 产品配置

- GIVEN 独立 App 或外部消费产品（如 ArkDeck）通过 `TraceProductConfiguration` 提供固定的 bundle URL、cache/staging/backup 根目录、最近文档 key、signpost subsystem、bundled parser 位置与执行策略（`TraceBundledParserExecutionPolicy`）
- WHEN 产品初始化 `TraceDocumentController` 或 `TraceOfflineInspectionService`
- THEN 共享模块仅使用该固定配置与该产品 bundle 内的 pinned TraceStreamer
- AND 单次打开 trace 的请求无法替换 parser 位置、执行策略或产品存储目录

> 注：本变更取代 `CHG-2026-001-native-product-consumer` 中仅面向 Rust Native Runtime（`TraceRustProductRuntime`、`arktrace-host-process`、XCFramework staging）的条文与场景 `AC-SYS-002-03`；通用纯 Swift `TraceProductConfiguration` 与 `TraceBundledParserExecutionPolicy` 能力保留。
