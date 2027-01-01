# RFC-0003: iOS 120Hz 流畅度、交互丝滑度、Apple HIG 对齐与性能自动化守卫

- **状态**：Implemented（核心批次 `#170` / `#186` / `#192` / `#194` / `#211` / `#381` 已合入）
- **关联 Issue**：#167（联动 RFC-0001 既有追踪项 `#84` / `#89` / `#91` / `#92` / `#103` / `#114` / `#139` / `#140` / `#141`）
- **作者**：@flipped0119
- **日期**：2026-12-10
- **代码基线**：`main @ 08da69d`（已核对在途 PR `#157` / `#158` / `#165`）
- **编号说明**：`RFC-0002` 已按 [`0001-amendment-1.md`](0001-amendment-1.md) 与 `#112` 预留给「服务端 APNs 推送、可操作通知、Live Activity 与 Watch 回归」，本专项采用 `RFC-0003`。

---

## 1. 背景与问题证据

HappyClaw Apple 在 RFC-0001 阶段 1–2 已完成了单写者 SQLite（`EventRouter` / `LocalStore`）、`AccountSession` / `SceneSession` 域隔离、会话列表增量分页（`SessionFeedModel`）、封闭 Markdown 块缓存（`MarkdownBlockView`）与基础 `RenderProbe`。但对比 **Persona iOS**、**Hermex（`uzairansaruzi/hermex`）** 以及 **Apple HIG / WWDC 2024–2026（iOS 26/27 Liquid Glass & 120Hz ProMotion）** 工程实践，对 `main @ 08da69d` 全链路逐行审查发现：当前仍有 **6 项 P0 帧预算/主线程阻断项、8 项 P1 交互丝滑度与 HIG 缺陷、4 项 P2 细节与观测守卫缺口** 未闭环。

### 1.1 外部标杆与 Apple HIG 横向调研摘要

| 维度 | Persona iOS | Hermex（`uzairansaruzi/hermex`） | Apple HIG / WWDC 24–26 指引 | HappyClaw iOS（`08da69d`）现状 |
| --- | --- | --- | --- | --- |
| **观测隔离** | 每会话独立 `SessionCell`；`@StoredValue` 替代 `@AppStorage`；`DraftReader`/`DismissHolder`/`ChatScratch` 微视图隔离；环境动作封装稳定引用对象 | 每会话独立 `@Observable ChatViewModel` + 大量 `@ObservationIgnored`；稳定环境闭包引用盒（ADR 0115）；仅流式锚点行接 live 字段 | WWDC23/25 *Optimize SwiftUI performance*：读取最小必要观察范围，避免根视图/容器订阅高频字典 | **缺口严重**：50 ms 流式刷写 `reducerBySessionKey` 仍经 `systemSnapshot` / `pendingInboxCount` / `isSessionRunning` 击穿根视图、侧栏、聊天外层与输入栏 |
| **流式渲染** | `DeltaPacer`（200 ms）→ 10Hz `CADisplayLink` 词边界 `StreamReveal` → `StreamChunks` 封存 + `StreamRepair` 无闪烁临时闭合；`endLive` 同拍无缝交接 | 50 ms 双缓冲 + `StreamingRevealGate` 词边界上屏；`replaceStreamingReply` 原地替换；流式思维链用 `UITextView` `textStorage.append`；6 KB 块封存 | 避免每帧重排整段富文本；保持 120Hz（`≤ 8.33 ms/帧`）稳定节奏 | 仅 50 ms 原始块直出，无词边界/显示节律；未闭合 `**`/`` ` ``/`[a](url` 闪烁；ZWSP 清理 O(N²)；结束时 3 次 ID 替换引起塌陷闪变 |
| **长消息与多媒体** | 超过 6 KB / 80 行的已定稿回复经 `AnswerParts` 懒拆多行；后台 `RowMemo.prewarm`（后台态停预热防 CPU watchdog）；`CGImageSourceCreateThumbnailAtIndex` 离主线程下采样 | `MarkdownCodeHighlighter` actor + 有界 `NSCache` 同步命中；80k 字符降级纯文本 + 单段 >300 内联防 1 MB 栈溢出；入屏加载 + 出屏转静态图 | WWDC *Image & Graphics Best Practices*：绝不在主线程 `UIImage(data:)` 全解码大图；所有缓存必须有界 | 单条长消息急切 `VStack`；Diff 逐行建 N 个 `Text`+`RoundedRectangle`；`body` 同步算 SHA-256；LaTeX 无缓存 11 遍正则；相册/剪贴板/相机主线程全解码重绘 |
| **滚动与锚定** | 反转 `ScrollView` + `ChatFollow` 单一状态机（按住即 `holdsBack` 冻结）+ `ChatPin` 展开原位锚定 + `ChatJumpRun` 像素对齐 `CADisplayLink` 跳转 | `ChatScrollObserver` KVO + `ChatScrollPositionController`（prepend/hold/reflow 无动画补偿）；流式 16 ms 合并无动画 snap；*反模式*：非懒 `VStack` + KVO 强行回拨对抗 SwiftUI `.bottom` 锚点 | 布局前决定锚点，避免事后 timer 补跳；滚动中禁止无关重排与同步写盘 | 静态 `.defaultScrollAnchor(.bottom, for: .sizeChanges)` 无按住冻结与展开锚定；1 pt `VisibleBand` 每帧回调；6 条 `Task.sleep` 轮询 + `surfaceToken` 整树重建；滚停同步 JSON 编码写 `UserDefaults` |
| **输入栏与键盘** | 单一 `ComposerBoxLayout` 保持 `TextField` 身份跨折叠不变；iOS 26 临界阻尼键盘弹簧 `interpolatingSpring(1, 555.027, 47.118)`；识别 iPad 悬浮键盘；IME 安全回车 | 折叠态保活 `UITextView`；展开跟随 `keyboardWillShow` 而非 `isFocused`；`markedTextRange` 保护 IME；>3000 字符大粘贴自动转附件芯片 | 键盘交互须与系统动画曲线同频；不丢 CJK IME 合成态；单次击键 `< 4 ms` | `TextField` 事后 `.onChange` 删 `\n` 引起 1 帧弹跳；忽略 `keyboardFrameEnd` 与曲线；每击键同步 `JSONEncoder` 写盘 + `UIPasteboard.hasImages` IPC；无大粘贴保护 |
| **Liquid Glass & HIG** | 集中 `.surface()`/`SystemCompat`；`ToastWindow` 独立窗口防遮挡零位移；所有动画受可见性+Reduce Motion 门控；44 pt 最低行高 | `AdaptiveGlassSurface` 三级降级；禁用裁剪区玻璃、禁 composer 外套 `GlassEffectContainer`、禁 `.mask` 渐隐；0 处主流程 `repeatForever` | iOS 26/27 HIG：玻璃仅用于浮动控件层；降透明须 100% 不透明；禁双侧栏（WWDC24 10147）与双胶囊；命中区 `≥ 44×44 pt` | 降透明下 `tinted` 玻璃仍 85% 透明；composer 玻璃垫在实色画布上且嵌套空容器+圆角冲突；Toast 在根 `ZStack` 被 `.sheet` 遮挡；全局字号硬编码 `.standard` 失效；iPad 双侧栏；多处 `<44 pt` 命中区 |
| **观测与 CI 守卫** | `FrameStats`（`CADisplayLink`+`CFRunLoopObserver`）+ Mach `MainThreadWatchdog` + `PerfScroll` + SwiftSyntax 隔离 lint + 栈帧预算 + Release `-O` 基准 | `HitchMeter` + `RenderProbe` 单测预算（注：PR CI 曾跳过） | Xcode 27 / WWDC26：Hitches 覆盖滚动与 Liquid Glass 动画；量化回归门禁 | 仅有 DEBUG 局部 `RenderProbe` 与默认跳过的 Debug `HappyClawScrollPerformanceUITests`；无帧间隔/卡顿看门狗/滚动连续性探针/Release `-O` 基准 |

> **关键借鉴边界（不照搬 Hermex 的 4 项已知缺陷）**：
> 1. **不采用非懒 `VStack`**：Hermex 聊天区用普通 `VStack` 导致翻旧页后视图树线性膨胀；HappyClaw 坚持 `#84` 规划的 `UICollectionView` + `UIHostingConfiguration` 复用池。
> 2. **不采用 KVO 事后对抗 SwiftUI `.bottom` 锚点**：在 UIKit 布局阶段原生保锚，比 SwiftUI 外部回拨更稳定。
> 3. **不每次调用 `new UIImpactFeedbackGenerator()`**：复用共享实例并在 `isPressed` 按下态按需 `prepare()`。
> 4. **不照搬纯空格切分导致 CJK 刷新减半**：中文/日文按标点与 2–4 字短簇切分，保持 10–15Hz 顺滑吐字。

---

### 1.2 `happyclaw-apple @ 08da69d` 深度源码审计清单

#### P0 — 直接击穿 120Hz（8.33 ms/帧）与 400 ms 冷启预算

1. **`P0-1` 20Hz `@Observable` 全树失效风暴**
   - **代码位置**：
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession+LocalStoreAndRouting.swift:366-389`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/HCSharedAppData.swift:71-103`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/HappyClawRootView.swift:118,155`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore+SystemIntegration.swift:10-22`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore+Workflows.swift:53-67`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift:727-739`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SessionsListView.swift:122,342,548-566`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SessionsListView+Directory.swift:93,470,493`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/ChatFeatureView.swift:144,165,192,247-252,344,423,489,494`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Composer/GlassChatComposer.swift:74`
   - **根因**：`EventRouter` 每 50 ms 刷写值类型字典 `sharedData.reducerBySessionKey[chatJid] = reducer`。其 `didSet` 复制并遍历整表；同时 `RootContentContainer.body` 读 `store.systemSnapshot` 和 `store.pendingInboxCount`（每拍双重全量遍历 `messagesBySessionKey` 所有会话消息并 `O(S log S)` 排序），`SessionsListContentView.body` 工具栏读 `store.pendingInboxCount`，目录侧栏与 `GlassChatComposer` 读 `isSessionRunning`（读 `reducerBySessionKey`），`ChatFeatureView.body` 8 处读 `scene.activeReducer`（还触发 `activeTodos`/`activeSessionDelegations` 倒序扫消息与 ISO8601 解析）。
   - **体感影响**：任意会话流式回复时，根容器、侧栏、聊天外层、40+ 行视图状态构建与输入栏以 20Hz 同步重算，主线程占用居高不下，iPad 分屏与 iPhone 边看流式边打字明显掉帧。

2. **`P0-2` 每次击键同步 `JSONEncoder` 写盘 + `UIPasteboard` 同步 IPC**
   - **代码位置**：
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/SceneSession.swift:71-85`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift:1024-1035,1122-1131`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Composer/GlassChatComposer.swift:355`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SessionsListView+Directory.swift:427`
   - **根因**：`scheduleDebouncedDraftPersistence()` 仅防抖 iCloud 同步，第 1026 行对每个字符输入同步调用 `saveLocalDrafts()`——遍历规范化全量草稿、写 `UserDefaults`、二次赋值 `draftsBySessionKey`（触发侧栏二次重算）并在 `@MainActor` 执行 `JSONEncoder().encode`。叠加 `GlassChatComposer.body:355` 每帧同步读 `UIPasteboard.general.hasImages`，触发跨进程 `pasteboardd` / Universal Clipboard IPC。
   - **体感影响**：快速打字与中文拼音连打时击穿 8.33 ms 帧预算，通用剪贴板激活时尤为明显。

3. **`P0-3` 冷启动 `@MainActor` IPC 与优先级反转风暴**
   - **代码位置**：
     - `Apps/iOS/Sources/HappyClawApp.swift:58-71`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AppEnvironment.swift:106-156,295-336`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore.swift:553-627,1051-1087`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession+LocalStoreAndRouting.swift:489-535,553-577`
     - `Packages/HappyClawCore/Sources/HappyClawCore/StateCache.swift:45-53`
     - `Packages/HappyClawCore/Sources/HappyClawCore/CloudSyncStore.swift:266-280`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/MessageOutboxStore.swift:275-355`
   - **根因**：首帧渲染前在 `@MainActor` 串行构造 `signedOutStore` 与已登录 `AppStore`（重复初始化两次），累计触发 10–14 次同步 Keychain IPC（`migrateLegacySynchronizableCredentials()` 跑 2–3 次）、4 次 `NSUbiquitousKeyValueStore.default.synchronize()`、`hydrateFromDiskCache()` 内 5 次 `HCStateCache.load`（`writeQueue.sync` 阻塞在 `.utility` QoS 队列造成优先级反转）以及 `HCMessageOutboxStore.loadReport`（`ioQueue.sync`）。
   - **体感影响**：冷启动首帧显著超出 400 ms Apple 预算，在 iCloud 慢网或老机型上白屏停顿感强。

4. **`P0-4` 120Hz 连续滚动 `VisibleBand` 几何回调 + 全行 `onGeometryChange`**
   - **代码位置**：`Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/ChatFeatureView.swift:237-245,308-325`
   - **根因**：`onScrollGeometryChange(for: VisibleBand.self)` 按 1 pt 精度监听 `top/bottom/contentHeight`，滑动期间每帧（高达 120Hz）在 `@MainActor` 回调；每条 `ChatMessageRow` 又叠加 `onScrollVisibilityChange` 与 `onGeometryChange(for: CGRect.self)`。
   - **体感影响**：拖滑与惯性滑行期间持续消耗主线程布局帧预算。

5. **`P0-5` 长回复急切 `VStack` + 主线程同步 SHA-256 / 正则 / Diff 视图爆炸**
   - **代码位置**：
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/MarkdownBlockView.swift:33-44,136,286-294`
     - `Packages/HappyClawCore/Sources/HappyClawCore/HighlightedCodeCache.swift:32-36`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/RichMarkdownSupport.swift:327,543-546`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Messages/ChatMessageRow.swift:44`
   - **根因**：单条长回复在单个 `LazyVStack` 项内急切渲染 50–150 个 Markdown 块；Diff 块逐行生成 N 个 `Text`+`RoundedRectangle`；非 Diff 块在 `body` 内同步算 `SHA256.hash` + 32 次 `String(format:)`；`HCLaTeXBlockView` 无缓存主线程跑 11 遍 `NSRegularExpression`；`HCMermaidDiagramCard` 在 `@MainActor` `.task` 跑边解析；`ChatMessageRow.body` 同步调用 `WorkspacePath.references`。
   - **体感影响**：长编码回答、大 Diff 或公式/图表滚入视口时出现 30–150+ ms 掉帧。

6. **`P0-6` 附件主线程全解码重绘 / 读盘 & 流式未闭合内联闪烁与 O(N²) ZWSP 清理**
   - **代码位置**：
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Composer/GlassChatComposer.swift:357-359,646-684`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/ChatMediaSupport.swift:43-75,603-605,624`
     - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/MessageShareAndSelectionSheets.swift:88-92,429-450`
     - `Packages/HappyClawCore/Sources/HappyClawCore/TextMemo.swift:114-133`
     - `Packages/HappyClawCore/Sources/HappyClawCore/MarkdownStreamingParser.swift:26-51`
   - **根因**：多图选择（最多 10 张）、剪贴板粘贴与相机拍照在 `@MainActor` 用 `UIImage(data:)` + `UIGraphicsImageRenderer` 解码重绘（48MP 照片峰值内存 ~192 MB）；`fileImporter` 主线程 `Data(contentsOf:)`；`AttachmentBitmapView` 用整段 Base64 字符串做 `.task(id:)`；流式未闭合 `**`/`` ` ``/`[text](url`/半截表格直接闪现原始符号；`InlineMarkdown.parse` 逐个 `firstIndex(of: zeroWidthSpace)` 删除呈 O(N²)。

#### P1 — 交互丝滑度、Apple HIG（iOS 26/27）与内存健康

7. **`P1-1` `AppLockCoordinator` 每次 `scenePhase` 切换 4 次主线程 Keychain IPC**：`AppLockCoordinator.swift:358-367` 在 `guard isEnabled` 之前调用 `reconcilePersistedState()`，未开应用锁的用户每次拉通知中心/控制中心/切应用均阻塞 4 次 `SecItemCopyMatching`。同时 `HCPrivacyShieldController.apply(...)`（`AppLockGateViews.swift:196-258`）无判等短路，每次父视图刷新重写窗口根视图。
8. **`P1-2` 滚动物理、流式交接闪变与节奏缺失**：
   - `ChatFeatureView.swift:303` 静态 `.defaultScrollAnchor(.bottom, for: .sizeChanges)` 无手指按下冻结（`holdsBack`）与行内展开原位锚定（`ChatPin`）；
   - `ChatScrollController.swift:558-578` 减速期点「回到底部」未清 `isUserScrolling`，在 Reduce Motion / 无动画跳转下被 `BottomSettleTracker` 误中止，随后 `.ended` 再次写回旧锚点；
   - `AppStore+ReadAnchors.swift:105-109` 每次手动滚停在主线程 JSON 编码最多 200 条锚点写 `UserDefaults`；
   - `ChatScrollController+Tasks.swift` 保留 6 条 `Task.sleep` 轮询 + `surfaceToken` 整树重建（衔接 `#84` 迁 `UICollectionView`）；
   - 流式结束经历 `streaming-turn` → `reply-<runId>` → `<server-id>` 三次行身份替换，且流式阶段所有代码块均 `deferHighlighting: true` 导致落盘瞬间高度塌陷 + 高亮闪变；
   - 缺少 10–15Hz 显示同步的词/CJK 边界流式展现节律。
9. **`P1-3` iOS 输入栏 IME 弹跳、键盘曲线失步、悬浮键盘失明与大粘贴卡死**：`GlassChatComposer.swift:83,242-280` 用 SwiftUI `TextField` + 3 个 `.onChange(of: composerText)` 事后删 `\n` 引起 1 帧高度弹跳且不检 `markedTextRange`；`ChatFeatureView.swift:523-528` 忽略 `keyboardFrameEnd`（把 iPad 悬浮键盘/硬件键盘快捷键栏误判为全高停靠键盘）与键盘动画时长/曲线；无大粘贴拦截，粘贴 100 KB 日志直接卡死主线程。
10. **`P1-4` Liquid Glass 规范违例与 GPU 过绘**：
    - `LiquidGlassSurface.swift:29` 在 `reduceTransparency` 下 `tinted: true` 用 `palette.accentSoft`（alpha 0.10–0.18）导致依然 85% 透明；
    - `GlassChatComposer.swift:398,431,609-611` 在 `.hcConcentricLiquidGlass` 内嵌套仅含实心按钮的 `HCGlassEffectGroup`、孤立 `.hcGlassMorphID("composer-plus")`，且 `24pt` `.clipShape` 与 `26pt` 同心圆角冲突；
    - `ChatFeatureView.swift:450-459` 将玻璃输入栏置于 `VStack` 底部实色 `palette.canvas` 之上，玻璃层白跑采样却无可折射内容；
    - `RunStatusViews.swift:211-238` 把 `.hcLiquidGlass` 放进 1Hz `TimelineView` 内部；`ChatFeatureView.swift:346-347` 条件装卸 `HCGlassEffectGroup` 阻断 morph；`SessionsListView.swift:200-208` 工具栏按钮内嵌 `Capsule()` 产生 iOS 26 双胶囊；`HCSheetClose` 未用原生 `Button(role: .close)`；`HCBrandMark` 每实例加 `.shadow` 触发离屏光栅化。
11. **`P1-5` Toast 遮挡、重连横幅顶推视口与壳层割裂**：
    - `HappyClawRootView.swift:61-80` `HCToastCapsule` 放根 `ZStack` 被所有 `.sheet` 遮挡，且根 `ZStack` 挂 `.animation(bouncy)` 污染同事务动画、无 VoiceOver 播报与上滑消除；
    - `ChatFeatureView.swift:128-170` `!wsConnected` 等横幅无防抖直接插入 `VStack`，回前台重连瞬间视口上下跳 44 pt；
    - `HappyClawRootView.swift:264-337` compact/regular `if` 分支切换销毁聊天与侧栏 `@State`；iPadOS `.sidebarAdaptable` 叠加 3 个子 `NavigationSplitView` 形成双侧栏；iPhone 冷启 `seedInitialCompactRouteIfNeeded` 异步带动画 push 闪屏；`ChatFeatureView.swift:522` 冗余 `.toolbar(.hidden, for: .tabBar)`；`CommandPaletteView` 硬编码 macOS 尺寸。
12. **`P1-6` DesignSystem 全局字号失效、未门控动画、触觉瑕疵与命中区不足**：
    - `HappyClawPalette.swift:231-236` `HappyClawThemeContainer` 在 `onAppear` 与 `onChange(of: preferences.textSize)` 中均硬编码 `HCSceneTextSizeApplier.apply(.standard)` 忽略用户字号设置（且若直接放开会与 `proseFont`/`HCScaledFont` 二次乘算）；
    - `HCLiveAgentOrb`、`HCLivePulseDot` 与 `RunStatusBar`（含 `interruptedAt != nil` 永久空转）未按 `scenePhase == .active` / 屏幕可见性暂停；`hcSymbolPulse`/`hcSymbolBounce` 与 Toast `.move` 过渡无视 Reduce Motion；
    - `HCHaptics.swift:13-87` 每次触发前同步 `prepare()`；筛选 chip 与置顶存在双触发触觉；`HCApprovalCard`（`PersonaAdaptedComponents.swift:442`）在自定义文本框每次打字触发 `.selection` 触觉；`MainShellView` 对程序化切 Tab 也弹触觉；
    - `SessionListRowView.==` 仅比 `palette.isDark` 漏比 `scheme`/`textSize`，同明暗切主题行色冻结；
    - 5 处 `<44 pt` 命中区（`SessionStatusFilterBar` chip ~34 pt、`HCGlassCircleButton` 40 pt、`HCEmptyStateView` ~38 pt、`HCToastCapsule` 36 pt、`AutomationGroupRowView` 40 pt）。
13. **`P1-7` 目录模式侧栏 `body` 现算 & 发送 3 次主线程 `ioQueue.sync`**：`SessionsListView+Directory.swift:426-517` 在 `body` 逐行调用 `HCRelativeTimeFormatter`、`InlineMarkdown.plainPreview`、`store.isSessionRunning`、`draftText`；单次发送消息在 `@MainActor` 执行 3 次 `HCMessageOutboxStore.saveSync`（`ioQueue.sync`）+ `releaseStagedAttachments`。
14. **`P1-8` 无界内存缓存**：`HCSharedAppData.messagesBySessionKey`、`turnTracesByKey`、`fileListingCache`、`autocompleteRootFilesBySessionKey` 与 `SceneSession.attachmentsBySessionKey`（内存存多 MB Base64）无 LRU 上限，也未监听 `UIApplication.didReceiveMemoryWarningNotification`。

#### P2 — 细节质感与观测守卫缺口

15. **`P2-1` 左滑引用手势（原则 `M5`）**：`ChatMessageRow.swift:365-457` 同时更新 `@GestureState` 与重复 `@State`、`if progress > 0.05` 中段结构插入、松手固定弹簧未接入 `DragGesture.Value.velocity`。
16. **`P2-2` 分页与相对时间细节**：`ChatFeatureView.swift:217-229` 分页 `.onAppear` 在向上惯性滑行时触发却被 `repinAfterPrepend` 因 `isUserScrolling == true` 跳过补偿；`SessionFeedModel` 空闲时相对时间冻结，60 s 后一次交互反而击穿快速路径触发全量 `O(N log N)` 重算。
17. **`P2-3` 正则回溯与后台保存**：`HCSyntaxHighlighter`/`LightweightSyntax` 字符串正则 `"(?:\\.|[^"\\\n])*"` 在超长未闭合引号上存在二次回溯风险；`handleAppDidEnterBackground` 刷盘缺少 `UIApplication.beginBackgroundTask` 保护。
18. **`P2-4` 自动化观测与 CI 守卫缺口**：缺少应用内 `CADisplayLink`+`CFRunLoopObserver` 帧率统计、DEBUG/TF Mach 主线程卡顿看门狗、滚动连续性探针、Release `-O` 基准门禁、`RenderProbe` 顶层全覆盖，以及 `@AppStorage`/无界 `NSCache`/`UIImage(data:)` 主线程/无 `relativeTo:` 硬编码字号/栈帧预算静态守卫。

---

## 2. 目标与非目标

### 目标（可量化硬指标）
- **120Hz 帧率与流畅度**：iPhone 120Hz ProMotion 滚动与流式回复期间，Hitch Time Ratio **`< 5 ms/s`**，主线程单帧 busy **`≤ 8.33 ms`**（60Hz `≤ 16.67 ms`），**`0`** 个 `≥ 250 ms` 主线程 hang。
- **渲染隔离预算（100 次流式 delta）**：`RootContentContainer` **`0`** 次、`SessionsListContentView` **`0`** 次、`GlassChatComposer` **`0`** 次、`ChatFeatureView` 外层 **`≤ 2`** 次、非活跃消息行 **`0`** 次、已封存 Markdown 块 **`≤ 1`** 次。
- **响应延迟**：冷启动 TTFF **`< 400 ms`**；前后台切回 **`≤ 300 ms`** 且 **`0`** 空白帧；输入栏单次击键主线程耗时 **`< 4 ms`**；左滑引用回弹具备手势末速度连续性（`M5`）。
- **内存稳定性**：连续打开/切换/关闭会话 10 次，常驻内存回落至基线 **`+5 MB`** 以内；收到内存告警能立即释放非活跃会话缓存。
- **Apple HIG（iOS 26/27）合规**：全仓 iOS 可交互控件命中区 **`≥ 44×44 pt`**；Liquid Glass 降透明模式 100% 不透明；Reduce Motion 下零位移动画与零后台空转动画；全局字号与系统 Dynamic Type 单一缩放源无截断、无双重放大。
- **自动化守卫**：在 CI 与本地构建中装入单向棘轮与 Release `-O` 性能回归基线，防止退化复发。

### 非目标
- **不替代 RFC-0001 的领域 Store 迁移**：`ChatStore` / `SessionsStore` / `WorkspacesStore` / `AppStore` 退场归属保持 `#91` / `#92` / `#93` / `#83`，本 RFC 仅补齐它们尚未覆盖的流畅度机制与性能契约，避免跨 PR 文件冲突。
- **不抢占 RFC-0002**：APNs 推送、可操作通知、Live Activity 与 Watch 回归留待 `RFC-0002`（`#112`）。
- **不新增第三方重型渲染框架**（如引入 WebView 主列表或替换 GRDB）。

---

## 3. 设计方案

整体优化分为 8 项架构与体验决策（`F1–F8`），按渲染数据流从底层状态到顶层视觉与观测闭环串联：

```mermaid
flowchart LR
    WS["EventRouter (50ms 批)"] --> F1["F1 LiveTurnStore (每会话引用盒)\n+ 增量 coarse 指标"]
    F1 --> F2["F2 10-15Hz 词/CJK 边界节律\n+ StreamInlineRepair + AnswerParts 懒拆行"]
    F2 --> F3["F3 滚动物理: holdsBack / ChatPin\n→ #84 UICollectionView 引擎"]
    KB["UITextView 原生输入栏\n+ 400ms 真防抖草稿"] --> F4["F4 键盘弹簧同步\n+ iPad 悬浮键盘适配 + 大粘贴芯片"]
    F3 --> F6["F6 Liquid Glass / ToastWindow\n/ 单侧栏 / 统一字号与可见性门控"]
    F4 --> F6
    LS["F5 冷启单次异步水合\n+ ImageIO 离主线程 + LRU 内存上限"] --> F6
    F6 --> F8["F8 HCFrameStats + Watchdog\n+ RenderProbe 全链路 + CI 棘轮"]
```

### F1. 观测隔离与零风暴状态流（解决 `P0-1`、`P1-7` 侧栏、衔接 `#91`/`#92`/`#114`）
1. **每会话 `LiveTurnStore` 引用盒**：将 `HCSharedAppData.reducerBySessionKey: [String: StreamTurnReducer]` 替换为 `@ObservationIgnored var liveTurnsBySessionKey: [String: LiveTurnStore]`（`@Observable final class`）。流式 delta 仅原地更新目标会话 `LiveTurnStore`；粗粒度状态（`streamingSessionKeys`、`waitingQuestionSessionKeys`）仅在开始/停止/等待提问跳变时写入。
2. **增量维护 `pendingInboxCount` 与 `systemSnapshot`**：将两者由每次读取遍历全库的计算属性改为存储在 `HCSharedAppData` / `AccountSession` 的增量字段，仅在粗粒度状态变更（会话流式起止、已定稿消息入库、工作项/自动化变更、会话列表变更）时更新；将 `RootContentContainer` 的 `.task(id: systemSnapshot)` 与 `.onChange(of: pendingInboxCount)` 移入 `AccountSession` 或零尺寸 sidecar 视图，彻底将 `RootContentContainer.body` 与流式隔离开。
3. **稳定环境动作盒（借鉴 Hermex ADR 0115 & Persona `DismissHolder`）**：把 `ChatMessageRow` 内每行新建的 `.environment(\.openURL, ...)` 及 3 个 `.sheet`/`.confirmationDialog` 提升到列表外层一次挂载，行内仅传递稳定的非观察动作引用盒；将 `ChatFeatureView` 中仅影响局部的观察（`scroll.showsJumpToBottom`、`activeTodos`、`activeSessionDelegations`、`activeContextUsage`）拆入独立子视图，移除零读者的死属性 `store.isChatKeyboardActive`。
4. **目录模式侧栏预计算快照**：`SessionsListView+Directory` 与 `MacTelegramShellView` 复用 `SessionTimestampCache`、`SessionTimeDisplay.Boundaries`、预计算 `plainPreview` 及粗粒度 `streamingSessionKeys`，封装为 `Equatable` 行视图，彻底消除 `body` 内日期解析、Markdown 剥离与 20Hz 重算。

### F2. 四层解耦流式渲染管线与长回复懒拆行（解决 `P0-5`、`P0-6`、`P1-2`）
1. **Layer 1 攒批**：保留 `EventRouter` 50 ms 合并，但仅写入目标 `LiveTurnStore.targetText`（`@ObservationIgnored` 或独立缓冲），不触动会话字典。
2. **Layer 2 CJK 感知显示节律（`HCStreamRevealClock`）**：
   - 参考 Persona `StreamRevealClock`（10–15Hz `CADisplayLink`、`CAFrameRateRange(minimum: 10, maximum: 15, preferred: 15)`）并修正 Hermex 仅按空白切分导致中文每两拍才吐一次的问题：
   - 拉丁语按空白/标点词边界切分；CJK 字符流按标点优先、无标点时每拍按动态速率（`minRate = 24 chars/s`，追赶速率 `waiting / 0.5s`）切分 2–8 字短簇；
   - 开启 `accessibilityReduceMotion`、中途进入已有 >80 字符、或回复 >32,000 UTF-16 字符时直接按 200 ms 节拍整段更新；离开屏幕或 `caughtUp` 时自动停止 `CADisplayLink`。
3. **Layer 3 流式无闪烁内联修补（`StreamInlineRepair`）与 O(N) 解析**：
   - 对 `!sealed` 尾部块临时闭合未配对 `**`、`*`、`` ` ``、`~~`，暂缓末尾半截 `[label](https://...` 与半截表格分隔行，流式 Mermaid/LaTeX 围栏未闭合前按纯代码块渲染避免反复触发图表重排；
   - 将 `InlineMarkdown.parse`（`TextMemo.swift:128-130`）删 ZWSP 改为单遍倒序删除（O(N)）；`MarkdownStreamingParser` 从 `reusable` 起原地截断追加，避免整数组拷贝；
   - **封存代码块即刻高亮**：改为 `deferHighlighting: !sealed`（而非 `!allowSelection`），流式期间已闭合代码围栏立即走后台 actor 高亮入缓存，避免落盘瞬间代码颜色闪变。
4. **Layer 4 稳定 Turn 身份与长回复 `AnswerParts` 懒拆行**：
   - 统一消息行稳定身份 `turnIdentity = deliveryRunId ?? clientMessageId ?? id`，流式转已定稿、本地乐观行转服务端 UUID 均保持同一行 ID，消除三次身份替换与高度塌陷；
   - 对超过 6,000 UTF-8 字节或 80 行的已定稿助手回复，按安全块边界（段落、标题、闭合代码块、表格）拆分为约 2,500–3,000 字节的 `AnswerPartRow` 直接扁平化进外层 `LazyVStack` / `UICollectionView`；
   - Diff 代码块改用单段预构建 `AttributedString`（按行着色 + 段落背景），淘汰 N 个 `Text`+`RoundedRectangle`；
   - `HighlightedCodeCache` 改用 64-bit FNV-1a/SipHash 或无 `String(format:)` 查表编码且仅算一次；`HCLaTeXMathFormatter.format` 入 `TextMemo`；`HCMermaidParser.parseEdges` 迁入 `OffMainWork.run`；`HCSyntaxHighlighter`/`LightweightSyntax` 用单遍线性扫描替代回溯正则并加长度上限。

### F3. 滚动物理与引擎演进（解决 `P0-4`、`P1-2`、`P2-1`、`P2-2`，衔接 `#84`）
1. **立即落地（兼容当前 SwiftUI 适配层）**：
   - 移除 `ChatFeatureView` 中 1 pt 精度每帧触发的 `onScrollGeometryChange(for: VisibleBand.self)` 与非必要每行 `onGeometryChange`，仅保留量化后的 `ScrollBottomBucket` 与滚动停稳采样；
   - 将 `.defaultScrollAnchor` 改为动态绑定：`scroll.followLatch.isFollowing && !scroll.isUserScrolling ? .bottom : .top`；手指按下时向 `StreamingTurnRow` 传冻结快照 `heldText`（`holdsBack`），杜绝文本在拇指下溜走；
   - `jumpToBottomAndSettle()` 立即清除 `isUserScrolling` 并抑制旧锚点写回；
   - `saveLastReadAnchors()` 改为会话切换 / `onDisappear` / 退后台落盘，消除每次滚停的 `UserDefaults` JSON 编码；
   - 分页 `.onAppear` 改为仅在滚动减速结束或距顶阈值稳定时执行前插；
   - 左滑引用手势（`HCSwipeLeftToQuoteModifier`）保持引用角标常驻用 `.opacity` 显隐、移除重复 `@State` 标志、松手用 `.interpolatingSpring(duration: 0.28, bounce: 0.12, initialVelocity:)` 继承手势末速度（原则 `M5`）。
2. **中期演进（融入 `#84` `UICollectionView` + `UIHostingConfiguration` 引擎）**：
   - 在自定义 `ChatCollectionLayout.prepare()` 内完成首帧直达锚点（闭环 `#53`）、前插零位移补偿（`prependOlder ≤ 1 pt`）与行内展开原位锚定（`ChatPin`：展开时锁定当前行 header 相对视口 Y 不动，新内容向下或底部向上生长）；
   - 参考 Persona `ChatJumpRun` 与 `JumpArrowTouch`：长距离跳转先无动画瞬移至距底 1 屏，再用像素对齐 `CADisplayLink` 滑完最后 1 屏，并在按钮上支持减速期 `touchesBegan` 立即响应；
   - 彻底删除 6 条 `Task.sleep` 滚动轮询与 `surfaceToken` 整树销毁重建。

### F4. iOS 原生级输入栏与键盘同步（解决 `P0-2`、`P1-3`）
1. **草稿真防抖与零剪贴板 IPC**：`scheduleDebouncedDraftPersistence()` 将 `saveLocalDrafts()` 纳入 400 ms 防抖（发送 / 切会话 / 退后台立即 flush），无变化时不重写 `draftsBySessionKey`；移除 `GlassChatComposer.body` 中的 `UIPasteboard.general.hasImages`，改为监听 `UIPasteboard.changedNotification` 与前台激活刷新缓存布尔值（或点击 `+` 菜单时按需检查）。
2. **iOS `UITextView` 原生输入桥接（`HCComposerTextView`）**：
   - 折叠/展开态保持同一 `UITextView` 实例，切换零丢焦、零掉帧；
   - 在 `textView(_:shouldChangeTextIn:replacementText:)` 内检查 `textView.markedTextRange == nil` 与硬件键盘修饰键，回车发送在入队前直接拦截，彻底消除 1 帧换行弹跳与 CJK IME 误发；
   - 在 `paste(_:)` 中拦截超过 16 KB（或 >3000 UTF-16 字符）的大段纯文本，自动转为可预览/删除的暂存文本附件芯片，防止主线程文本排版卡死。
3. **键盘曲线与 iPad 悬浮键盘精准适配**：
   - 解析 `keyboardFrameEndUserInfoKey` 与窗口底部交集高度，识别 iPad 悬浮/拆分键盘（`frame.maxY < window.bounds.maxY - 1`）与纯硬件键盘快捷栏（高度 `< 120 pt`），不误压缩输入栏行数；
   - 使用通知携带的动画曲线（或 iOS 26 系统键盘临界阻尼弹簧 `interpolatingSpring(mass: 1, stiffness: 555.027, damping: 47.118)`）驱动输入栏展开与底部列表跟移，移除 100 ms `Task.sleep` 延迟。

### F5. 冷启动加速、生命周期零阻塞与有界内存（解决 `P0-3`、`P0-6`、`P1-1`、`P1-7`、`P1-8`、`P2-3`）
1. **冷启动单次初始化与离主线程水合**：
   - `AppEnvironment` 仅按需惰性创建 `signedOutStore`，避免已登录冷启动构造 2 个 `AppStore`；
   - 去除 `AppStore.init` 内同步 `syncWithCloudNow` 与重复 `installStartupSecurity`，改由 `AppEnvironment` 在首帧后异步执行一次；
   - 为 `migrateLegacySynchronizableCredentials()` 加持久化完成标记，升级后全生命周期只跑一次；
   - `hydrateFromDiskCache()` 全量改用异步 `HCStateCache.loadAsync` 与 `HCMessageOutboxStore.loadReportAsync`；SQLite `LocalStore` 已有数据时跳过旧 blob；`agent_profiles` / `automations` / `work_items` 延后至对应 Tab 首次可见加载；移除主线程 `NSUbiquitousKeyValueStore.default.synchronize()`。
2. **`AppLockCoordinator` 零无效 Keychain IPC**：`sceneDidChangePhase` 在 `!isEnabled` 时跳过同步 `reconcilePersistedState()`（仅冷启动与 `.background -> .active` 异步核对一次）；`HCPrivacyShieldController.apply` 增加状态元组判等短路。
3. **多媒体与发送链路全异步**：
   - `PhotosPicker` / 剪贴板 / 相机图片均进 `OffMainWork.run(priority: .userInitiated)`，改用 `CGImageSourceCreateThumbnailAtIndex`（ImageIO）按目标最长边直接下采样，峰值内存降 >80%；`fileImporter` 读盘与 `HCMessageShareCardSheet` PNG 编码同样迁离主线程；
   - `AttachmentBitmapView` 的 `.task(id:)` 改用轻量稳定 `attachment.id`（禁止传整段 Base64）；
   - 发送路径移除 3 次主线程 `HCMessageOutboxStore.saveSync`，改用异步持久化或单一 `EventRouter` SQLite 写路径；`handleAppDidEnterBackground` 刷盘包裹 `UIApplication.shared.beginBackgroundTask`。
4. **有界内存与内存告警清理**：为 `messagesBySessionKey`（活跃 + 最近 12 个会话，其余回源 SQLite）、`turnTracesByKey`（100 条）、`fileListingCache`（50 条）加 LRU 上限；草稿附件改存磁盘临时文件引用而非内存 Base64；在 `AppEnvironment` 监听 `UIApplication.didReceiveMemoryWarningNotification` 一键清非活跃缓存。

### F6. Apple HIG（iOS 26/27 Liquid Glass）与多端壳层统一（解决 `P1-4`、`P1-5`、`P1-6`）
1. **Liquid Glass 全面对齐 Apple HIG**：
   - `HCLiquidGlassModifier` 在 `reduceTransparency || palette.reduceGlassEffects` 下先铺 `palette.elevated` 不透明底再叠 `accentSoft`，确保 100% 不透明；
   - `GlassChatComposer` 移除内部空 `HCGlassEffectGroup`、孤立 `hcGlassMorphID` 与冲突 `24pt` `.clipShape`，并通过 `ScrollView.safeAreaInset(edge: .bottom)` 真正悬浮于消息流之上（去掉玻璃下方的不透明 `palette.canvas` 垫板），让 `.scrollEdgeEffectStyle(.soft)` 与 Liquid Glass 产生真实折射；
   - `RunStatusBar` 将 1Hz `TimelineView` 收敛至纯计时 `Text` 叶子视图（`interruptedAt != nil` 时直接渲染静态文本，不启动 `TimelineView`），`.hcLiquidGlass` 移至外层；
   - `ChatFeatureView` 常驻 `HCGlassEffectGroup` 并赋予稳定 `.hcGlassMorphID`，实现流式状态胶囊与回底按钮丝滑形变；
   - `HCSheetClose` 在 iOS 26+ 直接使用原生 `Button(role: .close, action: action)`；`SessionsListView` 顶栏待处理入口去除内嵌 `Capsule()` 双胶囊；移除小尺寸 `HCBrandMark`（`<= 28pt`）逐实例 `.shadow`。
2. **独立浮层 `HCToastWindowController` 与防抖重连状态**：
   - 参考 Persona `ToastWindow`（并复用本仓 `AppLockGateViews.swift` 已验证的 `UIWindow` 模式）：新增 `windowLevel = .alert`（低于应用锁 `.alert + 1`）的点击穿透窗口承载 `HCToastCapsule`，彻底解决被 `.sheet` 遮挡与污染根 `ZStack` 动画问题，补齐上滑消除手势与 `AccessibilityNotification.Announcement`；
   - `!wsConnected` 断线横幅增加 1.5 s 防抖并以顶部浮层展示，消除回前台 44 pt 视口跳动。
3. **全局字号单一缩放源、可见性门控动画、触觉精修与 44 pt 命中区**：
   - `HappyClawThemeContainer` 真实应用 `HCSceneTextSizeApplier.apply(preferences.textSize)`，同时移除 `proseFont`/`codeFont`/`HCScaledFont` 中重复的 `* textSize.multiplier`，实现全 App 统一缩放且零双重放大；
   - `HCLiveAgentOrb`、`HCLivePulseDot` 与所有 `TimelineView` 按 `scenePhase == .active` + 屏幕可见性门控，后台/离屏零动画帧；
   - `hcSymbolPulse`/`hcSymbolBounce` 读 `accessibilityReduceMotion`；Reduce Motion 下 Toast/卡片过渡全部降级为 `.opacity`；
   - `HCHaptics` 移除触发方法内同步 `prepare()`（改为按压态 `prepareImpact`）；清除 filter chip、置顶与 `MainShellView` 程序化切 Tab 的双触发/误触发触觉；修复 `HCApprovalCard` 打字每键触觉；
   - 修复 `SessionListRowView.==` 漏比 `palette.scheme`/`textSize`/`brandAccentPreset`，并在 Porcelain 浅色模式给工作区标签更高对比度底色；
   - 将 5 处不足 44 pt 控件统一补齐 `≥ 44×44 pt` 命中区（iOS），`AutomationGroupRowView` 移除覆盖动态字号的硬编码 `.system(size:)`。
4. **多端壳层（iPhone / iPad / iPhone Duo / macOS）**：
   - `SessionFeedModel` 筛选/页码状态提升至 `SceneSession`，compact/regular 尺寸类切换（iPad Split View / Slide Over / iPhone Duo 折展）不丢失已加载会话页；
   - `AppEnvironment.makeSceneSession` 在已连接时同步播种选中会话，iPhone 冷启首次写入 `compactPath` 禁用动画，消除列表闪屏与重建首帧空白；
   - iPadOS 上避免 `.sidebarAdaptable` `TabView` 嵌套子 `NavigationSplitView` 双侧栏（采用 iPad 顶部悬浮 Liquid Glass Tab Bar `.tabViewStyle(.tabBarOnly)` 配 2 列 `NavigationSplitView`，或收口为单侧栏）；`CommandPaletteView` 改用 `.hcAdaptiveSheetFrame` 与 `HCSheetClose`；macOS 保持独立 `MacTelegramShellView` 并共享 `F1`/`F2`/`F5` 收益。

### F7. 列表体验收口（解决 `P1-6` 列表、`P2-2`）
- 解耦相对时间刷新与 `SessionFeed.snapshot` 排序：引入前台+可见性门控的 60 s 轻量定时器，仅原地刷新 `.today` 行的 `timeLabel`，不击穿快速路径，也不让“刚刚”永久冻结；
- 筛选态（`statusFilter != .all`）分页批量拉取后再合并刷新，减少逐页全表重算；
- `SessionFeedRenderedEntry` 预计算 `cardPosition`，消除 `SessionsListView` 中每帧 `Array(section.entries.enumerated())` 与重复 `SessionCardRowBackground` 构造。

### F8. 自动化性能观测与 CI 单向棘轮（解决 `P2-4`）
1. **运行时性能探针（`#if DEBUG || PERF_INSTRUMENTATION`，Release 零符号）**：
   - `HCFrameStats`：`CADisplayLink` + `CFRunLoopObserver(.afterWaiting / .beforeWaiting)` 统计帧间隔、主线程 busy、hitch ms/s（`>8.33ms` / `>16.67ms` / `>33ms`）；
   - `HCMainThreadWatchdog`（DEBUG / TestFlight）：独立后台线程 25 ms 探活，阻塞 `≥ 250 ms` 记录主线程调用栈并写入 `DiagnosticsLog`；
   - `HCScrollContinuityProbe`：滚动期间检测 `≥ 100 pt` 跳变、`prependOlder > 1 pt` 位移与流式手按位移；
   - `RenderProbe` 扩展至 `RootContentContainer`、`SessionsListContentView`、`GlassChatComposer`、`ChatFeatureView` 外层，在 `ChatRenderBudgetTests` 与 `SessionListRenderBudgetTests` 中锁定 100 delta 量化预算并纳入常规测试必跑项。
2. **Release `-O` 基准与 CI 静态守卫（`ci/check_engineering_guards.sh` / `ci/check_architecture_guards.sh`）**：
   - 新增 0 基线静态守卫：禁新增 `@AppStorage`、禁新增无界 `NSCache`（须设 `countLimit` 或 `totalCostLimit`）、禁 `@MainActor` 新增 `UIImage(data:)`、禁新增无 `relativeTo:` 的 `.font(.system(size:))`（衔接 `#141` 阶段 3）；
   - 新增 Debug 主线程栈帧大小检查脚本（警告单函数帧 `> 32 KB` / 拒绝 `> 64 KB`，保护真机 1 MB 主线程栈）；
   - 在 `HappyClawScrollPerformanceUITests` 中补齐 Release `-O` 模式下由 App 内 `--perf-autoscroll`（非 `axe` 外部无障碍驱动）驱动的 3 组场景数值门禁（Hitch Time Ratio `< 5 ms/s`、`>33 ms` 帧 `≤ 2`、打开会话/发送/回前台 `HCInteractionTiming` 实测断言）与 `XCUIApplication.performAccessibilityAudit(for: .hitRegion)`。

---

## 4. 替代方案与权衡

| 备选方案 | 结论 | 拒绝理由 |
| --- | --- | --- |
| 照搬 Hermex 非懒 `VStack` + KVO 事后回拨 SwiftUI 锚点 | **拒绝** | 翻旧页后视图树和内存无上限增长；KVO 事后与 SwiftUI 争夺 `contentOffset` 复杂度高且易产生回拨闪动。短期做轻量安全止血，中期按 `#84` 迁至 `UICollectionView` 布局前保锚更彻底。 |
| 流式渲染以 120Hz 逐帧重跑 `AttributedString(markdown:)` | **拒绝** | Persona 与本仓压测均表明 60–120Hz 全量 Markdown 排版会吃掉 ~300 ms/s 主线程，发热且丢帧；10–15Hz 词/CJK 边界节律 + 封闭块缓存是流畅度与功耗的最佳平衡点。 |
| 仅修复 `HCSceneTextSizeApplier.apply(preferences.textSize)` 而保留 `proseFont`/`HCScaledFont` 的 `* textSize.multiplier` | **拒绝** | 会导致聊天正文与缩放字体被系统 `UIContentSizeCategory` 和手动倍率双重放大，在 AX 档位必然溢出截断。必须统一为单一缩放源。 |
| 用外部无障碍工具（`axe`）驱动滚动压测 | **拒绝** | 实测表明外部无障碍树查询会让 `AXRuntime` 吃掉 40–70% 主线程时间，完全污染性能基线；必须用 App 内 `CADisplayLink` 自驱 `--perf-autoscroll` + `os_signpost`。 |
| 立即引入完整 SwiftSyntax CLI 工具链替换现有 bash CI 守卫 | **暂缓** | 现有 bash 守卫在 Linux `repo-checks` 毫秒级完成且无 Swift 工具链安装开销；本 RFC 先在现有脚本补齐高价值 0 基线守卫，后续按需在 macOS CI 阶段增量引入 AST lint。 |

---

## 5. 向后兼容、隐私安全与回滚

- **持久化兼容性**：
  - `UserDefaults` 草稿、ReadAnchor 与 `HCStateCache` 文件格式完全兼容，仅改变写入时机（防抖 / 异步）与加载路径（优先 `LocalStore`）；
  - `migrateLegacySynchronizableCredentials()` 一次性标记只记录布尔版本键（不含凭据），升级用户无缝迁移一次后不再重复扫描；
  - `AppLockCoordinator` 仅在 `isEnabled == false` 的常规 `scenePhase` 跳检，不影响已开启应用锁用户的任何安全边界（开启态与外部入口 `refreshForExternalEntry()` 仍严格校验）；
  - 全局字号单一缩放源调整后，现有 `preferences.textSize` 枚举值继续有效，视觉字号与“全局字号”语义一致。
- **TCC 隐私键与凭据脱敏**：
  - 不新增任何 TCC 权限；移除 `body` 周期性读取 `UIPasteboard.general.hasImages` 反而消除了 iOS 16+ 剪贴板访问横幅误触风险；
  - `HCMainThreadWatchdog` 仅记录符号化栈帧，严禁采集用户输入文本、消息正文或凭据，且默认仅在 `#if DEBUG || PERF_INSTRUMENTATION` 启用。
- **失败降级与回滚路径**：
  - `HCComposerTextView`（`UITextView` 封装）与 `HCStreamRevealClock` 均通过 Feature Flag（默认开启）提供向原 SwiftUI `TextField` 与直出流的即时回退能力，待稳定一个 TestFlight 周期后移除开关；
  - `HCToastWindowController` 在无法获取活跃 `UIWindowScene` 时自动降级回根视图 overlay；
  - `UICollectionView` 聊天列表引擎仍沿用 `#84` 既有 `hc.chat.legacySwiftUIList` 灰度开关直到 `#83` 清场。

---

## 6. 拆分与验证计划

按「止血 → 聊天丝滑 → HIG 精修 → 观测守卫」拆分为 **4 个 Wave（10 个独立小步 PR）**，每个 PR 聚焦单一主题、避免与 `#84`/`#91`/`#92`/`#103`/`#141` 冲突：

| Wave | PR 主题 | 解决编号 | 协同边界 | 核心验证 |
| --- | --- | --- | --- | --- |
| **Wave 1（止血）** | PR-1：`LiveTurnStore` + 增量 `pendingInboxCount`/`systemSnapshot` + 根/侧栏/输入栏零 20Hz 观察 | `P0-1`、`P1-7`(侧栏) | 协同 `#91`/`#92`/`#114` | `ChatRenderBudgetTests` + `SessionListRenderBudgetTests`（100 delta 根 `0` / 侧栏 `0` / 输入栏 `0`） |
| **Wave 1（止血）** | PR-2：草稿 400 ms 真防抖 + 移除 `body` `UIPasteboard` IPC + 异步 Outbox 持久化 | `P0-2`、`P1-7`(Outbox)、`P2-3`(后台任务) | 独立 | 击键渲染/持久化单测 + 退后台刷盘单测 |
| **Wave 1（止血）** | PR-3：冷启动单次初始化/异步水合 + `AppLockCoordinator` 禁用态零 Keychain IPC | `P0-3`、`P1-1` | 协同 `#158` | 冷启动 Keychain/KVS 调用次数单测 + 启动 TTFF signpost |
| **Wave 2（聊天丝滑）** | PR-4：流式四层管线（`HCStreamRevealClock` CJK 词边界、`StreamInlineRepair`、O(N) ZWSP、封存块即刻高亮、稳定 `turnIdentity`） | `P0-6`(流式)、`P1-2`(流式交接)、`P2-3`(正则) | 协同 `#114` | 流式 40 块 Markdown 单测 + Release `-O` 正则/解析性能单测 |
| **Wave 2（聊天丝滑）** | PR-5：长回复 `AnswerParts` 懒拆行 + Diff `AttributedString` + LaTeX/Mermaid 缓存与离主线程 + ImageIO 下采样 | `P0-5`、`P0-6`(图片/附件) | 独立 | 360 条长消息渲染单测 + 48MP 图片下采样内存峰值单测 |
| **Wave 2（聊天丝滑）** | PR-6：滚动物理止血（去 1pt `VisibleBand`、按住冻结 `holdsBack`、减速回底修复、防抖 ReadAnchor、左滑末速度 `M5`）+ `#84` 原生 `UICollectionView` 对接 | `P0-4`、`P1-2`(滚动)、`P2-1`、`P2-2`(分页) | 协同 `#84` | `ChatScrollControllerTests` + 模拟器 `prependOlder ≤ 1 pt` UI 测 |
| **Wave 2（聊天丝滑）** | PR-7：iOS `HCComposerTextView`（IME 安全回车 + 大粘贴芯片 + 键盘弹簧与 iPad 悬浮键盘同步） | `P1-3` | 独立 | 键盘高度/悬浮态单测 + 大粘贴转芯片单测 + iPhone/iPad 模拟器验证 |
| **Wave 3（HIG 精修）** | PR-8：Liquid Glass 规范修复 + 独立 `HCToastWindowController` + 防抖浮层重连状态 | `P1-4`、`P1-5`(Toast/横幅) | 协同 `#165` | iOS 26/27 模拟器亮暗+降透明截图对比 + sheet 上方 Toast UI 测 |
| **Wave 3（HIG 精修）** | PR-9：全局字号单一缩放源 + 动画可见性/Reduce Motion 门控 + 触觉去重 + 44 pt 命中区 + 壳层双侧栏/尺寸类保活 + 内存 LRU 清理 | `P1-5`(壳层)、`P1-6`、`P1-8`、`P2-2`(相对时间) | 协同 `#103`/`#140`/`#141`（PR `#157` 之后合入） | `performAccessibilityAudit(.hitRegion)` + AX5 截图 + 10 次开关会话内存测 |
| **Wave 4（观测守卫）** | PR-10：`HCFrameStats` + `HCMainThreadWatchdog` + `HCScrollContinuityProbe` + Release `-O` 基准 + CI 0 基线守卫 | `P2-4` | 独立 | `bash ci/check_engineering_guards.sh` + `bash ci/check_architecture_guards.sh` + `swift test -c release` + `--perf-autoscroll` 基线报告 |

### 统一验证门槛
1. **静态守卫**：`bash ci/check_engineering_guards.sh`、`bash ci/check_crash_guards.sh`、`bash ci/check_architecture_guards.sh` 全绿。
2. **Debug + Release (`-O`) 单测**：`swift test` 与 `swift test -c release` 全绿（含渲染预算、滚动状态机、流式修补与内存上限测试）。
3. **iOS 27 模拟器 / 真机实证**：
   - 使用 App 内 `--perf-autoscroll` 在 Release `-O` 构建采集前后对比（每组 ≥ 3 次，报中位数与最坏帧）：Hitch Time Ratio `< 5 ms/s`、`>33 ms` 帧 `≤ 2`；
   - iPhone / iPad 亮色、暗色、Reduce Transparency、Reduce Motion、AX5 截图验证及 `performAccessibilityAudit(.hitRegion)` 全绿；
   - 连续切后台（含软键盘展开）与 10 次会话切换内存/零空白帧验证。
