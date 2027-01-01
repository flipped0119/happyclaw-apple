# RFC-0007: 对标 Alma 视觉美学与体验重构（护眼深色色板、外观去反相、无闪烁思考预取、会话列表与工作区切换器精炼）

- **状态**：Implemented（`#351` 已合入）
- **关联 Issue**：#345（子项 #342、#343、#344）
- **日期**：2026-12-29

## 1. 背景与问题证据

结合 iPhone 实测截图，并将 `happyclaw-apple`（`origin/main` @ `405fdda`）与 `yetone/alma` iOS 原生实现（`Design/Theme.swift`、`Threads/ChatHomeTop.swift`、`Threads/ChatLines.swift`、`Threads/BackgroundSessionsView.swift`、`Settings/SettingsView.swift`、`Settings/AppIconSettings.swift`）、HappyClaw Web 端（`PhoneWorkspaceList.tsx`、`LazyTurnTrace.tsx`、`globals.css`）及 Persona Apple 端逐项源码对标，定位出四类高感知视觉与交互缺陷：

### 1.1 进入会话时已折叠历史思考反复闪烁刷新
- `AppStore+WorkspacesAndChat.swift` 每次进入会话水合完成后调用 `scheduleTurnTracePrefetch(for: key, limit: 3)`。
- `TurnTraceAndFollowUpsCoordinator.loadTurnTrace` 在 `isPrefetch == true` 时仍无条件执行 `store.turnTraceLoadingKeys.insert(cacheKey)`。
- `MessageTurnTraceDisclosure` 直接读取 `isLoading`，导致折叠态最近 3 条历史回复当场变为转圈 `ProgressView` +「正在加载思考过程…」，返回后再跳回耗时摘要，引发视觉闪烁与宽度跳动。
- `HCSharedAppData+LifecycleObservers.swift` 的 `purgeRefetchableCaches()` 在退后台/内存压力下清空非可见会话 `turnTracesByKey`，导致每次重进必复现。

### 1.2 外观设置页与设置中心底卡反相、孤立 Tab 球与视觉割裂
- **底卡反相（Figure-Ground Inversion）**：`HCThemedFormModifier` 与 `HCThemedGroupedListModifier` 给 iOS `Form`/`List` 铺设较浅的 `palette.canvas`（默认暖陶土浅色 `#FAF9F5`），但 `AppearanceAndSettingsViews.swift`、`PlatformHubView.swift`、`VoiceInputSettingsView.swift` 普遍硬写 `.listRowBackground(palette.surface)`（`#F0EEE6`，更暗发灰），呈现「浅底浮暗泥灰卡」，卡片内网格又铺浅色底形成三层反向套娃。
- **孤立悬浮齿轮球**：紧凑宽度下 push 进二级设置页未加 `.toolbar(.hidden, for: .tabBar)`，滚动时根 `TabView` 的 `.hcTabBarMinimizesOnScrollDown()` 将 TabBar 塌缩为左下角一颗孤立橙色齿轮按钮。
- **视觉语言撕裂**：6 个助手图标风格冲突（含突兀纯黑方块 `>_`），6 颗高饱和 Tailwind 彩虹点缀色配 2pt 纯黑外圈，稀释整体质感。

### 1.3 深色主题整体眼疲劳
对比 Alma `Design/Theme.swift` 与 HappyClaw Web `globals.css`：
- **纯黑光晕（Halation）**：`.neutral` 深色使用 `#000000` 画布 + `#FAFAFA` 主文（20.3:1 极高对比），`.porcelain` / `.teal` / `.midnight` 亦高达 17–18:1，暗环境阅读极易文字散光重影。
- **大面积强色偏**：9 套深色主题有 6 套将整个阅读底板与卡片染成深蓝/深绿/深紫/暖褐，长时间阅读引发色适应疲劳。
- **荧光霓虹状态色**：深色状态色无差别使用高饱和 Tailwind-400（`#4ADE80` / `#FBBF24` / `#F87171`），在暗底上刺眼喧哗（Alma 明确要求避免高饱和系统红绿橙并排刺眼）。
- **过亮描边与白边高光**：深色 `border` 与 `LiquidGlassSurface` fallback 白边（`0.22`）噪音过重。

### 1.4 手机端会话列表与工作区切换器杂乱、清晰度落后于 Web / Alma
- **工作区切换器 Sheet**：`WorkspaceScopeSwitcherView` 采用 `.listStyle(.plain)` + 透明行背景、缺顶部导航栏标题、底栏生硬全宽分割线；未选中行用 `checkmark.opacity(0)` 占位导致右侧留白空洞；`multi` 工作区全员显示相同灰 `square.stack.3d.up` 撞脸。
- **主列表顶部拥挤且左缘错位**：顶栏工作区标题被挤成 `happyclaw... ● ⌄`，且「平铺 / 按工作区分组」隐藏在弹出菜单最底端；普通空闲行硬留 15pt 空白 `SessionStatusDot` 占位列，与分组标题错位。
- **历史后台任务刷屏主列表**：展开 `后台任务 36` 直接在同一卡片内铺出几十条已结束 Worker，将下方正常对话完全挤出屏幕（Alma `BackgroundSessionsView` 已将历史后台会话收敛为单行入口）。

## 2. 目标与非目标

- **目标**：
  1. 彻底消除进会话时折叠态历史思考的加载闪烁，同时保留静默预取加速能力。
  2. 修复设置中心与外观页的底卡反相与二级页孤立悬浮齿轮球，精炼外观设置视觉一致性。
  3. 对标 Alma 重校准 9 套深色主题色板、低饱和状态色与弱边框，使深色阅读长时间舒适无眩光。
  4. 重设计工作区切换器 Sheet、主列表轻量视图切换/左缘对齐，并收敛主列表中的历史已结束后台任务展开。
- **非目标**：
  - 不新增冻结 `AppStore*.swift` 的成员或扩大其行数基线。
  - 不改动服务端 API 协议或数据库 Schema。
  - 不破坏 `HappyClawDesignTokens` 与 `HappyClawCore` 的无 `SwiftUI` 导入边界。

## 3. 并行拆分方案（互不重叠文件集 + 两段式攒批集成）

### 3.1 Track A（#342）：无闪烁思考预取 + 设置/外观页去反相与精炼
- **分支**：`feat/rfc-0007-track-a-trace-settings`
- **关键改动**：
  - `TurnTraceAndFollowUpsCoordinator`：`isPrefetch == true` 不再写入 `turnTraceLoadingKeys`（保留 `turnTraceInFlightTasks` 去重；若用户显式点击展开命中 in-flight prefetch，再将其提升为可见 loading 态并在结束时清理）。
  - `TurnTraceDisclosures`：仅在显式加载或已展开等待时展示 loading 提示，折叠态标题保持稳定。
  - `HCPlatformLayout` + `AppearanceAndSettingsViews` + `PlatformHubView` + `VoiceInputSettingsView`：iOS 分组表单与列表底色使用 `palette.groupedBackground`，单元格统一 `palette.groupedCard`；紧凑端设置二级页统一 `.toolbar(.hidden, for: .tabBar)`（用 `#if canImport(UIKit)`）。
  - 精炼外观设置页的助手图标与点缀色选择器（统一容器材质、收敛低饱和精致色阶、去除粗黑环与突兀黑块；必要时拆独立新文件控制单文件 < 800 行）。
  - 补齐 `TurnTracePrefetchStabilityTests.swift` 回归单测。

### 3.2 Track B（#343）：对标 Alma 的护眼深色色板与弱边框重构
- **分支**：`feat/rfc-0007-track-b-dark-palette`
- **关键改动**：
  - `HappyClawColorTokens`：重校准全部 9 套深色色板——画布收敛到护眼石墨炭灰阶梯（`#141417`–`#1B1B1F`，取消 `#000000` 纯黑与强色偏大底），`surface` `#1D1D21`–`#232327`，`elevated` `#242429`–`#2A2A30`，`codeBackground` `#111114`–`#17171B`；`textPrimary` 柔白（对比度落在 `[9.0, 14.5]`），`textSecondary >= 5.5:1`，`textMuted >= 4.5:1`；`success` / `warning` / `danger` 对标 Alma `Theme.Status` 降饱和去荧光；`border` 降反差；各主题通过克制微色温、`userBubble` 与 Accent 保持辨识度。
  - `HappyClawSemanticTokens` + `LiquidGlassSurface`：柔和化深色工作区哈希色、`statusSoft` 透明度与深色玻璃/卡片高光描边。
  - `AppearancePreferences`：同步更新过时的「纯黑 OLED」描述。
  - `HappyClawDesignTokensTests` / `HappyClawDesignSystemTests`：补强深色护眼契约单测（非纯黑画布、主文对比度上下限 `[7.0, 15.0]`、表面明度单调递增 `canvas < surface < elevated`、WCAG AA/AAA）。

### 3.3 Track C（#344）：会话列表精炼、后台任务收敛与工作区切换器重设计
- **分支**：`feat/rfc-0007-track-c-list-switcher`
- **关键改动**：
  - `WorkspaceScopeSwitcherView`：改用带 `NavigationStack`、inline 标题「切换工作区」、右上新建/关闭动作的 `.insetGrouped` 列表（`groupedBackground` 托 `groupedCard`）；移除未选中行 `checkmark.opacity(0)` 右侧空洞；移除底部生硬分割线。
  - `WorkspaceDirectoryComponents`：`WorkspaceSidebarIcon` 为无自定义 Emoji 且非单工作区 Agent 头像的工作区绘制柔和色调圆角微标（基于稳定工作区哈希色低饱和底 + 类别符号），消除多工作区撞脸。
  - `SessionsListView` / `SessionsListView+Toolbar` / `SessionListCardStyle` / `SessionListRowView` / 新增 `SessionListModeToggleBar.swift`：
    - 顶部提供轻量 Alma 风格「最近对话 / 按工作区」直达切换，减少切换层级并优化顶栏标题宽度。
    - 移除普通空闲行左侧 15pt 空白占位列，标题与分区头左缘对齐。
  - `SessionFeedModel+WorkItems` / `WorkItemFoldRowViews`：收敛主列表已结束后台任务展开上限（活跃/待处理照常显示，已结束任务超过 3 条时在主列表收口为「查看全部 N 条后台任务 ›」入口直达后台任务页）。
  - 补齐对应纯策略与视图回归单测。

## 4. 兼容性与回滚

- 无持久化格式破坏性变更（`HappyClawColorScheme` / `AppearancePreferences` rawValue 保持 100% 兼容）。
- 三个 Track 文件边界完全独立，任意单 Track 可独立 revert。

## 5. 验证与集成计划

- **第一阶段（并行开发）**：三个 Track 在各自独立 worktree 中完成代码、单测与秒级静态门禁（`ci/check_engineering_guards.sh`、`ci/check_architecture_guards.sh`），不在各分路重复执行重编译。
- **第二阶段（批集成验收）**：在单一批集成 worktree 合拢 RFC 文档与 Track A/B/C，统一跑 1 次增量编译、`bash ci/run_all_tests.sh`、代码评审门禁（score >= 90, 0 blockers）与 iOS 模拟器/真机浅深双色视觉验收。
