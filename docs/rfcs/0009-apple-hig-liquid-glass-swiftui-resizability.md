# RFC-0009: Apple HIG 极限 UI 优化（Widgets/全端 Liquid Glass、SwiftUI 性能与数据流、iPhone Duo/iPad 多窗解耦）

- **状态**：Implemented（`#359` 已合入）
- **关联 Issue**：#355（子项 #356、#357、#358）
- **基线**：承接 RFC-0008（#349）与工作区切换器精修 / APNs 静默修复
- **日期**：2026-12-29

## 1. 背景与审计证据

对照 Apple 官方 `swiftui-specialist`、`swiftui-whats-new-27`、`app-resizability` 及 Xcode 27.2 内置离线指南（`SwiftUI/UIKit/AppKit/WidgetKit-Implementing-Liquid-Glass-Design.md`、`SwiftUI-New-Toolbar-Features.md`）对全仓 UI 进行深度审计，同时结合真机反馈（工作区切换器分隔线/图标呼吸边距、冷启动多余「APNs 推送已激活」弹窗），梳理出以下核心缺口：

1. **Widgets Liquid Glass 与全端玻璃控件不完整（Track A / #356）**：
   - `HappyClawStatusWidget`、`HappyClawActivityWidget` 与 `FleetAvatarFace` 未读取 `@Environment(\.widgetRenderingMode)` 与 `@Environment(\.colorScheme)`，全量传死 `onDark: false`，无 `.widgetAccentable()` 与 `.widgetAccentedRenderingMode(...)`，在深色与 Tinted/Clear 液态玻璃主屏/锁屏上层级塌平或彩色图标糊白。
   - `HCLiquidGlassModifier`、`HCSymbolBounceModifier`、`HCAdaptiveSheet` 存在围绕 `content` 的 `if/else` 结构分支；灯箱/Toast/运行状态条玻璃交互未统一；`ServerLoginView` 存在 iOS 27 `@State` 宏反模式（声明赋初值 + `init` 再次赋值）及若干软弃用 SwiftUI API。
2. **聊天热路径 SwiftUI 失效风暴与悬浮玻璃折射阻断（Track B / #357）**：
   - `ChatRowAction`、`ChatImagePreview`、`HCMermaidDiagramCard`、`ChatMessageContextMenu` 通过 `@Entry` Environment 注入闭包或包闭包结构体（含 `(() -> AnyView)?`），每次父视图重绘触发整棵消息列表级联刷新；`ChatRowActionPresenter.body` 含同步副作用。
   - `ChatMessageRow.body` 读取 `selectedWorkspace?.customCwd`，传递订阅整表 `store.workspaces`。
   - `ChatScrollOverlay` 条件销毁重建 `GlassEffectContainer` 且缺少 `hcGlassMorphID`；`GlassChatComposer` 垫在不透明画布上阻断底部 Liquid Glass 折射；重型视图内挂有副作用 `.onChange` 与闭包 `Binding`。
3. **iPhone Duo / iPad 多窗与窗口缩放仍受 `userInterfaceIdiom` 与全局 `UIApplication.shared` 掣肘（Track C / #358）**：
   - `HCShellChromePolicy.isPadIdiom`、`DuoAdaptiveLayoutPolicy`、`GlassChatComposer.isDesktopLayout` 与 `HCPlatform.isPhone` 仍以设备 idiom 分支，导致展开态 iPhone Duo 被锁回紧凑壳层、iPad Slide Over / 台前调度窄窗保留大屏布局；多处 `Optional<UserInterfaceSizeClass>` 使用 `!= .compact` 判反。
   - `HCKeyboardFramePolicy` 与 `HCMermaidWebKitPage` 依赖 `UIApplication.shared.connectedScenes` 与 `window.screen`，在多窗口/外接屏场景会读错窗口或失效。
   - 列表 Toolbar 头像缺 `.sharedBackgroundVisibility(.hidden)` 出现双玻璃环、主次操作未用 `ToolbarSpacer(.fixed)` 分组、栏位仍用 `.safeAreaInset` 而非 iOS 26 `.safeAreaBar`、部分 `.ignoresSafeArea` 未限定边缘。

## 2. 目标与非目标

- **目标**：
  1. 补齐工作区切换器视觉精修（分隔线对齐、图标微标呼吸边距、主工作区专属图标、右侧计数对齐、Toolbar 胶囊分离）与静默常规 APNs 激活弹窗。
  2. 全量修复上述 P0/P1 与高收益 P2/P3 项，使 Widgets、Liquid Glass、Toolbar、SwiftUI 热路径数据流、iPhone Duo / iPad 多窗缩放全面对齐 Apple iOS 26/27 官方指南。
  3. 保持 `AppStore` 冻结、不涨 `ci/architecture-baseline.txt`、不引入新 `#if os(...)`（统一 `canImport`）、SPM 包继续兼容 `.iOS(.v18)` / `.macOS(.v15)` 的 `#available` 约束且避免 `@ToolbarContentBuilder` 内联 `if #available`。
- **非目标**：
  - 不更改底层同步/传输协议；不将 `AppStore` 内共享状态拆迁移出冻结边界（多窗 Toast 迁移留待后续专项评估，避免越界改 `AppStore`）。

## 3. 并行拆分方案（互不重叠文件集 + 两段式攒批集成）

- **基础提交（`fix/workspace-switcher-visual-polish`）**：`LiveActivityController.swift`、`WorkspaceScopeSwitcherView.swift`、`WorkspaceDirectoryComponents.swift` 及对应回归单测。
- **Track A（#356 · `feat/ui-extreme-glass-widgets`）**：`Apps/Widgets/Sources/{HappyClawStatusWidget,HappyClawActivityWidget,FleetAvatarFace}.swift`、`HappyClawDesignSystem/{LiquidGlassSurface,GlassComponents,TelegramDesignComponents,PersonaAdaptedComponents,MotionSystem,HCAdaptiveSheet}.swift`、`HCLightboxChrome.swift`、`ServerLoginView.swift`、`AppearanceAndSettingsViews.swift`、`RunStatusViews.swift` 等软弃用/玻璃文件 + `UIExtremeGlassAndTokensTests.swift`。
- **Track B（#357 · `feat/ui-extreme-swiftui-perf`）**：`ChatMessageContextMenu.swift`、`ChatImagePreview.swift`、`HCMermaidDiagramCard.swift`、`ChatScrollSelectionGate.swift`、`RenderProbe.swift`、`MarkdownBlockView.swift`、`ChatRowUIStateStore.swift`、`ChatRowAction.swift`、`ChatMessageRow.swift`、`ChatFeatureView.swift`、`ChatFeatureView+MessageList.swift` 等聊天热路径文件 + `ChatSwiftUIPerfAndIdentityTests.swift`。
- **Track C（#358 · `feat/ui-extreme-resizability-duo`）**：`HCPlatform.swift`、`HCPlatformLayout.swift`、`ScenePhaseEnvironment.swift`、`HappyClawPalette.swift`、`HCComposerTextView.swift`、`HCMermaidWebKitPage.swift`、`ChatLinkPress.swift`、`HCShellChromePolicy.swift`、`SectionShell.swift`、`DuoAdaptiveLayoutPolicy.swift`、`HappyClawRootView.swift`、`SessionsListView*.swift`、`GlassChatComposer*.swift`、`ComposerAutocompleteOverlay.swift`、`Apps/Shared/HappyClawSceneView.swift` 等 + `ResizabilityAndDuoExtremeTests.swift`。

## 4. 验证与发布计划

1. **阶段一（3 路并行）**：各路独立 worktree 完成编码、单测与秒级静态守卫（`check_engineering_guards.sh` + `check_architecture_guards.sh`），不各自重编译。
2. **阶段二（单一批集成）**：合拢 3 路分支至批集成 worktree → 统一跑双端增量编译（`HAPPYCLAW_SYSTEM_EXTENSIONS=YES dev build-ios` + `dev build`）与全量/定向测试 → **Codex Review（≤2 轮，无实锤 P0/P1 直接放行）** + **Opus Review Gate（≥90 分，0 blockers）** → 提交总 PR（`Closes #355, #356, #357, #358`）合入 `main` → 触发 `release.yml`（`targets=ios`, `system_extensions=on`）发 TestFlight 并清理临时 worktree。
