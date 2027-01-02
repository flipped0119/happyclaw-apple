# HappyClaw Apple Design System

> 单真相源（Single Source of Truth）。适用于 iOS / iPadOS / iPhone Duo / macOS 全端原生 UI 开发与评审。
> 修改任何可见界面前，请同时对照 [AGENT_CHECKLIST.md](AGENT_CHECKLIST.md) 执行满载视觉验收。

---

## 1. 核心哲学

- **ChatGPT × Alma 克制原生美学**：以对话正文、代码/Markdown 可读性与低干扰阅读节奏为第一优先级，Chrome 退居幕后。
- **原生优先，零装饰性堆砌**：优先使用系统原生 `List`、`Form`、`NavigationStack`、原生 `Toolbar`、`Liquid Glass` 与 SF Symbols；禁止为视觉新鲜感自造非标控件或额外入口。
- **输入框绝对克制红线**：**严禁在聊天输入框放置语音按钮和打电话按钮**。语音听写等低频能力不常驻主输入胶囊，保持底部单行胶囊极致干净。
- **零功能膨胀**：不增加无明确高频价值的悬浮工具栏、状态横幅或重复切换器；新增任何常驻 UI 元素前先评估是否可收敛至现有胶囊或菜单。

---

## 2. Liquid Glass 纪律

实现入口：`HCLiquidGlassModifier`（`Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/LiquidGlassSurface.swift`）、`HCNativeGlassButtonModifier`（`HCNativeButtonStyles.swift`）。

1. **适用边界（Floating Chrome Only）**
   - **允许**：悬浮导航/标题胶囊（`ChatTitleCapsule`）、侧栏展开/收起圆形玻璃键、悬浮玻璃抽屉（`UIGlassEffect`）、底部 48pt 悬浮输入药丸（`GlassChatComposer`）、独立 32pt 排队条、返回底部圆形按钮、`HCToastCapsule`、灯箱悬浮控制键。
   - **禁止**：密集文字滚动列表、消息正文气泡、代码/表格卡片、常规设置表单行。正文与分组卡片一律使用 `HCPaperCard` + 0.5pt hairline。
2. **严禁伪玻璃与递归样式（CI 门禁 `plain_button_liquid_glass`）**
   - 禁止在同一个 `Button` / `Menu`（或其 label）上混用 `.buttonStyle(.plain)` 与 `.hcLiquidGlass(...)`（伪玻璃无原生按压高光与形变反馈）。
   - 禁止在自定义 `ButtonStyle` / `PrimitiveButtonStyle` 内递归调用 `.buttonStyle(.glass)` / `.buttonStyle(.glassProminent)`。玻璃按钮必须通过 `ViewModifier` 封装 `.hcNativeGlassButtonStyle(prominent:tint:shape:)`。
   - 合法例外：玻璃容器（如 `HStack` Toast 或搜索胶囊）外层挂 `.hcLiquidGlass(...)`，内部独立子按钮使用 `.buttonStyle(.plain)`。
3. **无障碍与回退契约**
   - 所有玻璃表面**必须**同时响应 `@Environment(\.accessibilityReduceTransparency)` 与 `palette.reduceGlassEffects`。
   - iOS 26+ 使用 `.glassEffect(usesOpaqueFallback ? .identity : resolvedNativeGlass, in: shape)` 保持视图身份稳定（避免 `if/else` 销毁重建导致输入框失焦），不透明回退到 `palette.elevated` + 0.5pt hairline。
   - 相邻悬浮玻璃控件必须放入同一 `GlassEffectContainer` 共享光学折射与高光融合。

---

## 3. 核心组件契约

| 组件 / 表面 | 权威实现 | 硬性视觉与交互契约 |
|---|---|---|
| **移动端悬浮输入框** | `GlassChatComposer`、`HCComposerMetrics` | 空闲态 **48pt** 单行悬浮玻璃药丸（`capsuleFieldHeight = 44pt` + 上下各 `2pt` 内距）；悬浮于 Home Indicator 安全区上方时 `dockBottomPadding = 0pt` 紧贴底边透底；软件键盘弹出或无底安全区时保持 `8pt` 间距并切平面 `palette.elevated` + 0.5pt hairline；**零死黑 `HCFooterFog` 底部遮罩**，滚动消息正文必须完整透过药丸可见；严禁放语音/电话按钮。 |
| **独立排队条** | `QueuedFollowUpsPanel`、`HCComposerMetrics` | 与主输入药丸物理分离为独立 **32pt** 悬浮玻璃胶囊（`detachedQueuedTrayRadius = 16pt`，与下方 48pt 药丸保持 `queuedTrayCapsuleSpacing = 6pt` 间距），绝不把主输入框撑成双层巨型盒子。 |
| **单列原生设置 Sheet** | `PlatformHubView`、`AppearanceAndSettingsViews` | Sheet 内嵌设置**强制单列 `NavigationStack`** + `.hcReadableDetailMargins()`；零歪头双栏拼贴、零三行说明书冗余文案、外观预览单层直给；右上角使用标准 `HCSheetClose`。 |
| **卡片、阴影与语义色** | `HCPaperCard`、`HappyClawPalette` | 视觉层级依赖背景明度差、**0.5pt hairline** 描边与原生玻璃；`Packages/HappyClawFeatures/Sources/` 严禁新增裸 `.shadow(`（CI 门禁 `feature_raw_shadows`）；所有彩色语义走 `palette.*`（`palette.danger` / `palette.warning` / `palette.success` / `palette.accent` 等），严禁新增 `Color.red` / `.foregroundStyle(.orange)` 等硬编码色（CI 门禁 `feature_hardcoded_palette_colors`）。 |
| **思考过程预览** | `StreamingTurnRow`、`MessageTurnTraceDisclosure`、`StreamTurnReducer+ThinkingTail` | 流式思考态采用**无框 3 行实时预览**（不套厚重边框卡片），折叠与展开切换不得触发消息列表跳动或高度抖动。 |
| **后台任务状态** | `BackgroundWorkDockView`、`HCTaskRows` | 多路后台子任务收敛为**单胶囊入口**（`chat-background-work-capsule`），点击展开详情；禁止在输入区上方平铺多行任务卡片挤压对话视口。 |
| **侧栏入口与悬浮抽屉** | `HCDuoHomeController`、`UnifiedSidebarComponents` | 展开与收起统一采用原生 SF Symbol **`sidebar.leading`**（`◧`，44pt 原生玻璃圆形按钮）；展开态为圆角悬浮玻璃抽屉（宽 `280–340pt`，默认 `316pt`，边衬 `10pt`，圆角 `26pt`），**100% 不挤占对话区宽度**；隐藏抽屉顶部多余空白导航栏，将收起键集成至 `SidebarMinimalHeaderRow` 同一行。 |

---

## 4. iPhone Duo 4+1 姿态契约

权威实现：`HCDuoHomeLayoutPolicy`（`Packages/HappyClawCore/Sources/HappyClawCore/HCDuoHomeLayoutPolicy.swift`）、`HCDuoHomeController`（`Shell/HCDuoHomeController.swift`）、`DuoAdaptiveLayoutPolicy`。

### 四种设备姿态

1. **外屏折叠（`compact`）**
   - 触发：实测容器宽 `< 600pt`（含外屏 `466×678pt` 及合盖一帧 `horizontalSizeClass` 滞后瞬态）或 `.compact` trait。
   - 表现：紧凑单栏 `NavigationStack` 导航；严禁挂载任何双栏分屏或残留侧栏壳层。
2. **展开平展（`tall` 竖屏 / `wide` 横屏）**
   - 触发：实测容器宽 `≥ 600pt`（含内屏 `669×951pt` / `951×669pt` 及 iPad 常规窗），近方形采用 `16pt` 滞回（`nearSquareHysteresisPoints`）防抖。
   - 表现：对话主视图 `secondaryHost` 恒占 **100% 容器宽度**；侧栏 `primaryHost` 以圆角原生 `UIGlassEffect` 悬浮抽屉覆盖滑出（120Hz 纯 `transform` 跟手拖拽、点击遮罩收起、点选会话自动收起），绝不压缩聊天排版。
3. **左右半折书本态（`book`）**
   - 触发：`UIHingeInteraction`（`0.035 rad` 死区 + 文本焦点 / IME / 旋转保护）检测到物理半折。
   - 表现：将同一个活体 `primaryHost` / `secondaryHost` 无损迁入 iOS 27.1+ `UIArrangementViewController(.split)` 沿折痕分列，基于 presentation-layer `visiblePaneFrames()` 驱动 `CASpringAnimation` 滑移；严禁通过 SwiftUI `if/else` 销毁重建 `ChatFeatureView`。
4. **上下半折立式桌面态（Tabletop）**
   - 触发：横屏水平折痕半折态。
   - 表现：上半屏专注消息阅读流，下半屏承载输入与交互操作，核心控件与阅读行严格避开物理折痕区域。

### +1 全局运行时铁律

- **iOS / iPadOS / Duo 零 `UISplitViewController` / `NavigationSplitView`**：全仓 UIKit 运行时禁止实例化 `NavigationSplitView` 或 `UISplitViewController`（CI 门禁 `uikit_navigation_split_views = 0`），彻底杜绝 iOS 27 `_UISplitViewControllerAdaptiveImpl._solveLayout` 4 GB 死循环 OOM。仅 macOS 专属文件（`Mac*.swift`）或非 UIKit 编译分支允许保留 `NavigationSplitView`。
- **静止态零根视图 `.blur(radius:)`**：`Shell/` 壳层视图严禁直接挂载 `.blur(radius:)`（CI 门禁 `root_shell_blur_modifiers = 0`），杜绝全屏 GPU 离屏合成掉帧。
- **窗口级自适应**：禁止以 `UIDevice.current.userInterfaceIdiom` 或 `UIScreen.main` 决定布局；所有断点必须读取容器实测尺寸与 `@Environment(\.horizontalSizeClass)`。

---

## 5. Dynamic Type 分层原则

- **Chrome 封顶 `.xxxLarge`**：导航标题胶囊、工具栏圆形按钮、侧栏头部与底部悬浮胶囊、灯箱控制键等固定几何控制层，统一使用 `.dynamicTypeSize(...DynamicTypeSize.xxxLarge)`，保证特大字体下触控靶区不互相遮挡或裁切出屏。
- **正文与编辑区放行 AX5**：消息 Markdown 正文、代码/引用块、思考与工具轨迹详情、设置表单正文与多行输入编辑区不得封顶，完整放行至 `.accessibility5`。
- **语义字号强制**：所有 UI 文本必须通过 `.hcFont(...)` / `Font.hc(...)` 声明；裸 `.system(size:)` 由 `ci/check_engineering_guards.sh` 拦截（仅限极少数固定装饰徽章经 `hc-allow-fixed-font: <原因>` 豁免）。

---

## 6. 动效、触觉与 CI 静态单调门禁

- **动效与触觉**：所有 SwiftUI 动画必须经 `HCMotion.resolve(..., reduceMotion:)`；所有触觉反馈必须经 `HCHaptics`；禁止 `.repeatForever` 与 `< 1s` 高频 `TimelineView`（由 `ci/check_engineering_guards.sh` 强制）。
- **5 条 Design 单调下降 CI 门禁**（实现于 `ci/swift_boundary_metrics.py` + `ci/check_architecture_guards.sh`，基线位于 `ci/architecture-baseline.txt`，受 `ci/check_baseline_monotonicity.py` 保护，只降不升）：

| 指标名 | 拦截红线 | 范围 |
|---|---|---|
| `uikit_navigation_split_views` | UIKit 路径实例化/继承 `NavigationSplitView` 或 `UISplitViewController`（锁定 `0`） | `Packages/` 与 `Apps/`（排除 `Apps/macOS/`、`Mac*.swift` 与非 UIKit 编译分支） |
| `plain_button_liquid_glass` | `.buttonStyle(.plain)` 与 `.hcLiquidGlass` 混用（伪玻璃）及 `ButtonStyle` 内递归 `.buttonStyle(.glass)` / `.glassProminent`（锁定 `0`） | 全仓生产 Swift 源码 |
| `root_shell_blur_modifiers` | `Shell/` 壳层视图直接挂载 `.blur(radius:)`（锁定 `0`） | `*/Shell/*.swift` |
| `feature_raw_shadows` | 业务视图裸写 `.shadow(`（禁止新增，仅允许收敛下降） | `Packages/HappyClawFeatures/Sources/` |
| `feature_hardcoded_palette_colors` | 业务视图绕过 `palette.*` 硬编码 `Color.red` / `.foregroundStyle(.orange)` / `.tint(.red)` 等标准色（禁止新增，仅允许收敛下降） | `Packages/HappyClawFeatures/Sources/` |
