# RFC-0008: 多形态适配升级（iPad 侧栏释放与 Tab 保活、iPhone Duo 折合连续性、宽屏锁定 Sheet）

- **状态**：Implemented（`#351` 已合入，后续由 `#386` / `#387` / `#395` 持续演进）
- **关联 Issue**：#349（子项 #346、#347、#348、#350）
- **基线**：承接 RFC-0007（#345）
- **日期**：2026-12-29

## 1. 背景与问题证据

对标 `yetone/alma` iOS 原生多形态实现（`DuoHome.swift`、`PageSheet.swift`、`ThreadsView.swift`、`SideTabs.swift`）审查 HappyClaw Apple 的 iPhone / iPhone Duo / iPad / iPad-on-Mac / macOS 适配逻辑，识别出四处核心体验缺口：

1. **iPad / iPad-on-Mac 侧栏卡片套娃挤压宽度**：
   - `SessionsListView.swift` 在 320pt 侧栏里仍采用 `.listStyle(.insetGrouped)`，左右各扣 16pt 卡片边距后有效内容宽仅 ~288pt，长标题与状态标签过度截断，且与原生系统/Alma 侧栏割裂。
2. **iPad `HCSectionShell` 与 macOS `MacTelegramShellView` 切 Tab 销毁重建丢状态**：
   - 切换「对话 / 智能体 / 自动化 / 设置」时只挂载当前分支，切出再切回会重建 `ChatWorkbenchView` 或侧栏列表，丢失列表滚动位置与局部浏览上下文。
3. **iPhone Duo 展开竖持底部 TabBar 遮挡与多态布局缺失**：
   - 当前仅按 `horizontalSizeClass` 二分，展开 Duo 竖持（`regular` 且 `width < height`）仍套系统底 `TabView`，底栏容易浮在聊天输入框与搜索栏上方（Alma `DuoLayout` 明确区分 `compact` / `tall` / `wide` / `book`，在竖持及分屏下半窗自动隐藏底栏）。
4. **折叠/展开或分屏拖宽瞬间 Sheet/Popover 闪关丢状态**：
   - 依赖 `if usePopover { .popover } else { .sheet }`（如 `WorkspaceScopeSwitcherView`）在 `horizontalSizeClass` 闪烁时会触发 SwiftUI 整棵弹出树卸载重挂；同时 iPad / 展开 Duo 上的高密度页面（文件浏览、终端日志、代码 Diff 评审）仍用窄 Form Sheet，浪费大屏空间。

## 2. 目标与非目标

- **目标**：
  1. 释放 iPad / iPad-on-Mac 侧栏有效宽度，实现 iPad/Mac 切 Tab 滚动保活且不泄漏隐藏页焦点。
  2. 为 iPhone Duo 建立清晰的窗口多态策略（`compact` / `tallRegular` / `wideRegular`），展开竖持不再让底栏压迫输入框，折合时保持会话路由连续。
  3. 引入对标 Alma `PageSheet` 的 `HCAdaptiveSheet` 锁态机制，消除宽窄切换导致的 Popover/Sheet 闪关，并优化大屏高密度 Sheet 尺寸。
- **非目标**：
  - 不改动冻结的 `AppStore*.swift`，不新增 `#if os(...)`（统一使用 `#if canImport(...)`）。
  - 不引入私有 UIKit 铰链私有 API（保持 App Store / TestFlight 100% 审核合规）。

## 3. 并行拆分方案（互不重叠文件集 + 两段式攒批集成）

### 3.1 Track A（#346）：iPad 侧栏去重卡片 + iPad/Mac 切 Tab 保活
- **分支**：`feat/rfc-0008-track-a-sidebar-tab-keepalive`
- **独占文件**：
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SessionsListView.swift`
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SessionsListView+Toolbar.swift`
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SectionShell.swift`
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/MacTelegramShellView.swift`
  - 新增 `Packages/HappyClawFeatures/Tests/HappyClawFeaturesTests/SidebarAndTabContinuityTests.swift`

### 3.2 Track B（#347）：iPhone Duo 多态适配与展开竖持防底栏遮挡
- **分支**：`feat/rfc-0008-track-b-duo-adaptive-layout`
- **独占文件**：
  - `Packages/HappyClawCore/Sources/HappyClawCore/AdaptiveNavigationPolicy.swift`
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/HCShellChromePolicy.swift`
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/HappyClawRootView.swift`
  - 新增 `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/DuoAdaptiveLayoutPolicy.swift`
  - 新增 `Packages/HappyClawFeatures/Tests/HappyClawFeaturesTests/DuoAdaptiveLayoutTests.swift`

### 3.3 Track C（#348）：宽屏锁态弹出层与大内容 Sheet 尺寸优化
- **分支**：`feat/rfc-0008-track-c-adaptive-sheet`
- **独占文件**：
  - 新增 `Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/HCAdaptiveSheet.swift`
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/WorkspaceScopeSwitcherView.swift`
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Workspaces/WorkspaceFilesBrowserSheet.swift`
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Status/BackgroundTaskLogDetailView.swift`
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/WorkspaceReviewViews.swift`
  - 新增 `Packages/HappyClawDesignSystem/Tests/HappyClawDesignSystemTests/HCAdaptiveSheetTests.swift`

### 3.4 Track D（#350）：灵动岛与锁屏 Live Activity 对标 Alma 视觉重设计
- **分支**：`feat/rfc-0008-track-d-live-activity`
- **独占文件**：
  - `Apps/iOS/system-extensions.yml`
  - `Apps/Widgets/Assets.xcassets/HappyClawMark.imageset`（明暗双套 21 KiB 轻量品牌标）
  - `Apps/Widgets/Sources/{FleetAvatarFace,FleetDesignTokens,FleetIslandPrimitives,FleetLiveActivity}.swift`
  - `Apps/Widgets/README.md`

## 4. 验证与合入计划
- 第一阶段：4 路在独立 worktree 中由 Codex 完成代码、单测与秒级静态门禁。
- 第二阶段：合拢至单一批集成 worktree，统一跑增量编译（含 `HAPPYCLAW_SYSTEM_EXTENSIONS=YES` 校验 Widgets 扩展）、`bash ci/run_all_tests.sh`、`dev build-ios` 与审查门禁（score >= 90, 0 blockers）。
