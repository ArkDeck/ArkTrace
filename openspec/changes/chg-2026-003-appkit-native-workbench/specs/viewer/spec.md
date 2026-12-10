# Spec Delta

> Change: CHG-2026-003-appkit-native-workbench
> Target capability: `openspec/specs/viewer/spec.md`

## MODIFIED Requirements

### Requirement: REQ-APP-003 Timeline stays the primary region

细则：AT-APP-003、AT-APP-009、AT-APP-011。

主界面 SHALL 包含原生 `.unifiedCompact` Toolbar（含文档状态胶囊与 `⇧⌘F` 事件搜索）、Track Sidebar（原生 `.sourceList` `NSOutlineView` 与 `⌘F` 进程过滤）、Timeline（原生 `NSScrollView` 直挂 `TimelineNSView`）和可停靠 Inspector（支持右侧 `.trailing` 与底部 `.bottom`），阅读顺序为 Sidebar，然后 Timeline，然后 Inspector。Sidebar 与详情区之间使用 1px 细分割线零缝隙贴合，Timeline SHALL 保持主区域。空间不足时 SHALL 先折叠 Inspector；用户可通过工具栏与 View 菜单快捷键（`⌘0` 切换侧边栏、`⌥⌘0` 切换检查器）折叠与恢复面板，每个被折叠的 pane SHALL 有可见且可用键盘到达的展开控件。轨道名称与进程分组标题 SHALL 完整换行显示而不进行尾部截断。

#### Scenario: AC-APP-003-01 窄窗口先收起 Inspector

- GIVEN 已打开一个 trace 的窗口
- WHEN 停靠轴上的可用空间小于 Timeline 与 Inspector 的最小尺寸之和
- THEN Inspector 折叠
- AND Timeline 仍是主区域
- AND 展开 Inspector 的控件可以键盘到达

#### Scenario: AC-APP-003-02 快捷键与双搜索直达原生控件

- GIVEN 已打开一个 trace 的主窗口
- WHEN 用户按下 `⌘F`、`⇧⌘F`、`⌘0` 或 `⌥⌘0`
- THEN `⌘F` 将 AppKit first responder 精确落焦到侧边栏进程过滤框，`⇧⌘F` 落焦到工具栏 Trace 搜索框（均不显示外圈 focus ring）
- AND `⌘0` 与 `⌥⌘0` 分别切换侧边栏与检查器的折叠状态，且保留 Timeline 作为主区域

#### Scenario: AC-APP-003-03 原生旗标编辑与区间分析工作台

- GIVEN 已打开一个 trace 并在时间轴放置旗标或框选时间区间
- WHEN 用户点击时间标尺上的旗标，或在 Inspector 查看区间分析表
- THEN 旗标标签编辑器以原生 `NSPopover` 锚定在旗标几何位置并随滚动或失焦自然提交/关闭
- AND 区间分析以原生多列可调整列宽/可排序 `NSTableView` 展示切片聚合、线程状态分布、Top 线程与 CPU 利用率，并支持点击切片聚合行在时间轴定位
