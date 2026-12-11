# 体验与可靠性原则

这份文档把「手感好、不白屏、不丢数据」拆成可以检查的规则。它不另立架构：每条原则都落在
[RFC-0001](../rfcs/0001-architecture-reset.md) 和[修订 1](../rfcs/0001-amendment-1.md) 已经定下的层和组件上，
归属写的是现有 issue。现状对照和缺口见 [2026-12-08 差距审计](experience-principles-audit-2026-12-08.md)。

## 怎么用

- 写 PR 时，在模板「涉及的体验原则与验证证据」一栏列出碰到的原则编号（如 `M3`、`S1`），并给出对应守卫的结果。
- 每条原则有四项：**定义**（一句话）、**规则**（本项目可检查，尽量带数字）、**守卫**（谁来证明它成立）、**归属**（层与 issue）。
- 守卫只认可自动执行的东西：单测、`RenderProbe` 预算（`ChatRenderBudgetTests`）、XCTest 性能指标
  （`HappyClawScrollPerformanceUITests`）、`os_signpost` 区间（`HCInteractionTiming`）、`ci/` 下的静态检查、
  [回归用例](regression-cases.md)。标「待建」的守卫还不存在，建好之前该原则只能靠评审。
- 标「补充」的条目不在最初的清单里，是落地时必须一起守住的。
- 数字是预算不是目标：超出就是缺陷，不需要再讨论「够不够流畅」。

## 全局预算

| 指标 | 预算 | 说明 |
|---|---|---|
| 点击到可见反馈 | ≤100 ms | 高亮、按下态、触觉或乐观插入，至少一样在 100 ms 内出现 |
| 主线程每帧 | ≤8 ms（120 Hz）/ ≤16 ms（60 Hz） | Info.plist 开了 `CADisableMinimumFrameDurationOnPhone`，按 120 Hz 设计 |
| 会话列表滚动 | 超预算帧合计 <300 ms，>33 ms 的帧 ≤2 个 | 单次 3 屏快速滑动，真机 |
| 回前台到内容可见 | ≤300 ms，空白帧 0 个 | 恢复时保留旧快照，新数据到了再替换，失败也不清空 |
| 冷启动到首屏内容 | ≤1 s（有缓存时显示缓存） | 会话同步创建，状态为 `restoring`，零次 `.id` 重挂（修订 1 条目 6.10） |
| 流式输出 | 每 100 个 delta 最多 2 次聊天 body 求值，侧栏 0 次 | 修订 1 条目 3.1 |
| 已封闭的 Markdown 块 | 封闭后最多求值 1 次 | 修订 1 条目 3.2 |
| 切换 `isSending` | 0 次行 body 求值 | 修订 1 条目 3.3 |
| 恢复时 REST | 每个数据域最多 1 次；解锁 0 次 | 修订 1 条目 2.10 |
| 命中区 | ≥44×44 pt（iOS），≥28×28 pt（macOS） | 视觉图标可以小，`contentShape` 要够大 |

---

## 一、交互层

### I1 触摸容差

- **定义**：手指不是像素，可点区域要比看到的图形大。
- **规则**：iOS 上每个可点控件的命中区 ≥44×44 pt，macOS ≥28×28 pt；视觉尺寸小于此的图标用
  `.contentShape(Rectangle())` 加 `.frame(minWidth:minHeight:)` 扩大，不靠放大图标。相邻两个命中区不重叠。
- **守卫**：待建：`run_ios_smoke_and_audit.sh` 加一项可访问性审计（`XCUIApplication.performAccessibilityAudit`
  的 `.hitRegion`）。
- **归属**：ui · DesignSystem 按钮原语；各 feature 随模块迁移（#103 起）。

### I2 滞回

- **定义**：进入和退出一个状态用两个不同的阈值，避免在边界上来回切换。
- **规则**：贴底跟随用 `HCChatScrollPolicy` 的三个阈值：距底 ≤`followReArmThreshold`（14 pt）重新跟随，
  距底 >`bottomDetectionThreshold`（80 pt，流式时 150 pt）才算离开；新增的二态判断（显示/隐藏回到底部按钮、
  顶栏折叠）同样必须有两个阈值，差值 ≥2 倍。
- **守卫**：`HCChatScrollPolicy` 单测；回归用例 17（贴底重定位互相触发来回抖动）。
- **归属**：ui · ChatScrollController（#84）。

### I3 输入缓冲

- **定义**：用户在系统忙时的输入不丢、不乱序，忙完按顺序处理。
- **规则**：运行中发送的消息进跟进队列（`FollowUpMode.queue`）而不是被拒；输入框内容在发送确认前不清除，
  失败时原样回到输入框（含引用和附件）。冷启动、恢复中（`restoring`）期间的点击排队，不吞掉。
- **守卫**：回归用例 20（发送失败后输入内容丢失）；发件箱单测。
- **归属**：domain · ChatStore（#91）。

### I4 手势消歧

- **定义**：多个手势可能同时识别时，用方向、距离和比例先判定意图，再接管。
- **规则**：横向手势（左滑引用、行侧滑）要求横向位移 ≥10 pt 且横向/纵向 ≥1.5 才接管
  （`HCSwipeToQuotePolicy`）；纵向滚动和系统边缘返回优先，任何自定义手势都不能让 120 Hz 纵向滚动掉帧或被劫持。
  新增手势必须把判定写成纯函数策略并单测。
- **守卫**：`HCSwipeToQuotePolicy` 单测；`HappyClawScrollPerformanceUITests`。
- **归属**：ui · 聊天行（#84 拆分 ChatComponents）。

### I5 指针捕获
- **定义**：手势一旦被某个控件接管，在结束前后续事件都归它，不在中途转交。
- **规则**：消歧只在手势开始的那一次判定，结果写进 `@GestureState`（如 `.undecided / .horizontal / .vertical`）；
  判定为 `.vertical` 后本序列内自定义手势不再响应，判定为 `.horizontal` 后不再把事件让给滚动。
  消歧阈值与判定函数放在同一个纯函数策略里（I4），视图只读结果。
- **守卫**：策略单测覆盖「接管后反向移动不改判」；待建：拖动中途反向的 UI 测试。
- **归属**：ui · 聊天行（#84）。

### I6 指针取消
- **定义**：手势被系统打断（来电、滚动接管、视图消失、App 进后台）时，状态回到起点，不触发动作。
- **规则**：手势中的临时状态一律放 `@GestureState`（取消时系统自动复位）；确需 `@State` 的，必须同时在
  `onEnded`、`.onDisappear` 和 `scenePhase != .active` 三处复位。动作只在 `onEnded` 且位移过阈值时触发，
  取消路径不触发动作、不发触觉。
- **守卫**：待建：`check_engineering_guards.sh` 统计 `DragGesture` 所在文件里不带 `@GestureState` 的手势
  （基线只降不升）；待建：拖到一半切后台的 UI 测试。
- **归属**：ui · 聊天行（#84）。

### I7 触觉反馈
- **定义**：触觉确认一个已发生的离散事件，不用来装饰。
- **规则**：
  - 只经 `HCHaptics` 发出，尊重用户开关；不在新代码里用 `.sensoryFeedback`，避免两套开关。
  - 与视觉同帧：触觉在改变界面的同一个主线程回合里发出，不等网络回包（发送在点击时 `medium()`，
    不在服务端确认后）；网络结果另用 `success()` / `error()`，且只在用户仍停留在该界面时发。
  - 一个用户动作最多一次触觉；连续事件（滚动、流式输出、拖动过程）不发触觉；手势只在越过触发阈值的那一刻发一次，
    回退到阈值内再越过不重复发（与 I2 滞回同一阈值）。
  - 同一语义同一强度：选择变化 `selection()`、轻点 `light()`、发送/置顶 `medium()`、完成 `success()`、
    停止运行等需警示的 `warning()`、失败 `error()`。
  - 已知会马上触发的场景（手势开始、长按开始）先调用 `HCHaptics.prepare(_:)` 预热，消除首发 50–100 ms 的引擎唤醒延迟。
- **守卫**：`ci/check_engineering_guards.sh` Guard 9（禁止 `Haptics.swift` 之外出现 `.sensoryFeedback(`、
  `UI*FeedbackGenerator`、`NSHapticFeedbackManager`、`CHHapticEngine`）；`MotionAndHapticsStage2Tests`；
  待建：`prepare` 预热的单测（#186 集成时预热被删，须补回）。
- **归属**：ui · DesignSystem（`HCHaptics`）。

### I8 惯性滚动

- **定义**：松手后的减速由系统物理决定，代码不在减速过程中改写位置。
- **规则**：用户滚动或减速期间（`scrollActivity.isUserScrolling`）禁止任何程序化 `scrollTo`；
  流式输出贴底靠 `.defaultScrollAnchor(.bottom, for: .sizeChanges)`，不在每个 delta 调 `scrollTo`。
- **守卫**：`HappyClawScrollPerformanceUITests`（`scrollDecelerationMetric`，真机看 hitch）；回归用例 17。
- **归属**：ui · ChatScrollController（#84）。

### I9 滚动吸附

- **定义**：程序化定位落到有意义的边界（一条消息的顶部、列表底部），而不是任意偏移。
- **规则**：恢复阅读位置落在锚点消息顶部（容差 `anchorTopInsetTolerance` 30 pt，落在视口上部 45% 内）；
  跳转搜索结果居中；回到底部贴住最后一行。
- **守卫**：回归用例 16；`AnchorRestoreTracker` 单测。
- **归属**：ui · ChatScrollController（#84）。

### I10 橡皮筋

- **定义**：越过边界时阻力递增而不是硬停，松手回弹。
- **规则**：可拖动控件越过触发点后按阻尼衰减（`HCSwipeToQuotePolicy.dampedOffset`），最大位移有上限（68 pt）；
  不禁用系统 ScrollView 的回弹。
- **守卫**：策略单测。
- **归属**：ui · 聊天行（#84）。

### I11 悬停意图
- **定义**：指针经过不等于想看；短暂停留后才展开悬停内容，离开后略延迟再收起。
- **规则**：macOS/iPadOS 指针悬停显示的操作（行内按钮、预览）进入延迟 ≥150 ms，离开延迟 ≥100 ms；
  指针在两个悬停目标间移动时，已展开的内容直接切换，不重新计进入延迟。悬停只能显示，不能改变状态；
  同样的操作必须另有点击或上下文菜单入口（触屏没有悬停）。统一经一个 `hcHoverIntent` 修饰符实现，
  不在业务代码里直接写 `.onHover` 加计时器。
- **守卫**：待建：`check_engineering_guards.sh` 禁止 DesignSystem 之外出现 `.onHover(`；修饰符的计时用纯函数单测。
- **归属**：ui · DesignSystem、平台壳（#103）。

### I12 防重复点击（补充）

- **定义**：一次意图只产生一次副作用。
- **规则**：有副作用的按钮在动作进行中禁用或忽略重复触发（发送以 `isSending` 为闸）；网络请求另有幂等 id 兜底
  （见 D3），界面层的防抖不是唯一保障。
- **守卫**：发送路径单测；回归用例 20。
- **归属**：domain · ChatStore（#91）。

### I13 键盘避让（补充）

- **定义**：键盘出现时，输入框和正在看的内容都不被遮挡，也不跳动。
- **规则**：用系统 safe area（`.safeAreaInset(edge: .bottom)`）承载输入框，不手算键盘高度；键盘弹出时
  贴底的会话保持贴底，阅读中的会话保持阅读位置（滚动意图 `keyboardShown`）；列表 `.scrollDismissesKeyboard(.interactively)`。
- **守卫**：待建：键盘弹出前后可见首行不变的 UI 测试。
- **归属**：ui · ChatScrollController（#84 修订 1 的 `keyboardShown` 意图）。

### I14 可访问性（补充）

- **定义**：动态字体、VoiceOver、减少动态效果打开后，功能完整、布局不破。
- **规则**：
  - 字号用语义样式（`.body`、`.caption`）或 `.system(size:relativeTo:)`，不用写死的 `.system(size:)`。
  - 每个只有图标的按钮有 `accessibilityLabel`。
  - 所有动画经 `HCMotion.resolve(_:reduceMotion:)`；`reduceTransparency` 下玻璃效果降级为实色。
  - 最大辅助字号（AX5）下主要页面不截断关键操作。
- **守卫**：待建：`performAccessibilityAudit`；`check_engineering_guards.sh` 禁止新增 `.font(.system(size:` 不带 `relativeTo`。
- **归属**：ui · DesignSystem；设置相关见 #102。

---

## 二、动效与响应层

### M1 感知延迟

- **定义**：用户感觉到的是第一个反馈出现的时间，不是任务完成的时间。
- **规则**：点击到可见反馈 ≤100 ms；超过 400 ms 的操作必须显示进行中状态；网络请求不能挡在第一个反馈前面
  （先切选中态、先插入乐观消息、先显示缓存）。
- **守卫**：`HCInteractionTiming`（`os_signpost` 区间，子系统 `io.happyclaw.interaction`，覆盖 `inspector_open`、`session_open`、`message_send`、`foreground_resume` 四类核心交互，按窗口 `scope` + 单调 `token` 隔离）与 `InteractionTimingTests`；待建：在 UI 性能测试里自动汇总区间分位数。
- **归属**：ui；数据侧由各领域 Store 提供同步可读的快照（#91、#92）。

### M2 帧间隔稳定

- **定义**：每帧准时交付比平均帧率高更重要；一次 50 ms 的卡顿比持续 100 fps 更显眼。
- **规则**：滚动和动画期间主线程每帧 ≤8 ms；`body` 里不做日期解析、排序、过滤、Markdown 解析和 store 查询；
  这些在模型里预计算。会话列表单次 3 屏快速滑动：超预算帧合计 <300 ms，>33 ms 的帧 ≤2 个。
- **守卫**：`HappyClawScrollPerformanceUITests`（`testChatHistoryScrollPerformance`、`testConversationFeedScrollPerformance`，
  真机看 hitch 指标）；`RenderProbe` 预算。
- **归属**：ui · SessionFeedModel（#92、#121）、ChatStore 与渲染预算（#91、#114）。

### M3 弹簧动画
- **定义**：交互动画用物理弹簧，不用固定时长的缓动曲线。
- **规则**：
  - 动画参数只取 `HCMotion` 的 token，经 `HCMotion.resolve(_:reduceMotion:)` 尊重减少动态效果；需要新曲线就加 token。
  - 跟手或可能被打断的动画（拖动回弹、面板、输入框形变、列表增删）只用弹簧（`.spring` / `.smooth` /
    `.interpolatingSpring`）；贝塞尔曲线（`.timingCurve`、`.easeOut`）不能从当前速度接续，只允许用于不可打断的一次性过渡，
    token 注释里必须写明理由。现有 `composerSwap`、`composerPress`、`composerRelease` 属于此类，改动时优先换成等效弹簧。
  - 同一语义只留一个 token：`gestureReset` 与 `gestureSettle(initialVelocity:)` 重复，前者删除。
  - 长期方向：把 token 从 `Animation` 改成不透明的 `HCMotionToken`，只有 `resolve` 能产出 `Animation`，
    由类型系统而不是正则保证「不经 resolve 就用不了」，Guard 8 的局部变量漏洞随之消失。
- **守卫**：`ci/check_engineering_guards.sh` Guard 8（拦截 `MotionSystem.swift` 之外的硬编码曲线，以及同一行把未包装
  `HCMotion.<token>` 传给 `withAnimation` / `.animation`；先赋给局部变量再传入不会被命中，评审把关，直到改成 `HCMotionToken`）；
  `MotionAndHapticsStage2Tests`。
- **归属**：ui · DesignSystem（`HCMotion`）。

### M4 可中断动画
- **定义**：动画进行中用户可以再次操作，新动画从当前状态接着走，不等上一个结束。
- **规则**：用基于状态的 SwiftUI 动画，目标值变了就直接 `withAnimation` 到新目标，弹簧会从当前位置和速度重定向；
  不用 `Task.sleep` / `DispatchQueue.main.asyncAfter` 串接动画步骤（多段用 `completion:` 或 `PhaseAnimator` /
  `KeyframeAnimator`）；动画期间不禁用交互，不设 `isAnimating` 之类的锁去忽略点击。
- **守卫**：待建：`check_engineering_guards.sh` 禁止新增与 `withAnimation` 同文件的 `asyncAfter`（基线只降不升）；
  `Task.sleep` 数量由 #84 的守卫收敛。
- **归属**：ui · DesignSystem、ChatScrollController（#84）。

### M5 速度连续
- **定义**：手势松手时的速度传给后续动画，物体不突然停或突然加速。
- **规则**：拖动结束后的回弹、吸附一律用 `HCMotion.gestureSettle(initialVelocity:)`，速度取 `DragGesture.Value.velocity`；
  `initialVelocity` 是归一化速度：`手势末速度 ÷ 剩余位移`（剩余位移为 0 时传 0），直接传 pt/s 会让弹簧瞬间弹飞。
  归一化写在策略纯函数里。拖动过程中位置直接跟手，不包 `withAnimation`。
- **守卫**：待建：归一化函数单测（含剩余位移为 0、反向速度）。现状：`gestureSettle` 尚无调用方，左滑引用回弹仍用
  不带速度的弹簧，本条未落地。
- **归属**：ui · 聊天行（#84）。

### M6 对象恒常

- **定义**：同一个东西在界面上始终是同一个视图，更新时原地变化，不销毁重建。
- **规则**：`ForEach` 的 id 是服务端稳定 id 或客户端幂等 id，乐观消息被服务端确认时 id 不变或用
  `matchedGeometryEffect` 衔接；不用 `.id(...)` 强制重建整块内容来解决状态问题，除非是真的换了对象（切换会话）。
- **守卫**：`ci/check_architecture_guards.sh` 待加：统计 `.id("\(` 形式的整块重建点；回归用例 10。
- **归属**：ui · ChatScrollController（#84）、ChatStore（#91）。

### M7 空间连续
- **定义**：界面切换说明东西从哪来、到哪去。
- **规则**：从列表进聊天用系统导航转场；附件预览用 `.matchedTransitionSource` + `.navigationTransition(.zoom)`；
  新消息从输入框方向进入（`HCMotion.freshRowTransition`）；浮层从触发它的控件方向出现、收回原处。
  不在没有空间关系的地方做位移动画；减少动态效果时位移改为淡入淡出，不取消状态变化本身。
- **守卫**：评审。
- **归属**：ui · Shell（#103）。

### M8 乐观更新

- **定义**：先按预期结果更新界面，再等服务端确认；失败时回滚并告诉用户。
- **规则**：发送消息、置顶、重命名、删除先改本地，失败回滚并保留用户输入（失败消息可见可编辑）；
  回滚不能覆盖期间到来的服务端新数据（以服务端为准，墓碑防回写）。
- **守卫**：回归用例 18（置顶回写）、20（发送失败）。
- **归属**：domain · ChatStore（#91）、SessionsStore（#92）。

### M9 渐进式渲染

- **定义**：先出能看的，再补全细节；不等全部就绪才显示。
- **规则**：打开会话先显示内存或磁盘缓存，再显示网络结果；代码高亮、图片缩略图异步补上，先占位不改变高度；
  长消息已封闭的块不再重算（修订 1 条目 3.2）。
- **守卫**：`ChatRenderBudgetTests`（封闭块求值次数）；回归用例 10。
- **归属**：ui · 渲染预算（#114）。

### M10 背压与按帧合批（补充）

- **定义**：生产快于消费时，在边界上合并，不让每个事件都穿透到界面。
- **规则**：WebSocket 的 `text_delta`/`thinking_delta` 合并后再写入可观察状态，合并间隔 ≤50 ms（目标是按显示帧对齐）；
  终态、快照、错误事件前强制 flush（开发规范 §2.7）。合并后的写入只能让正在显示的那一行失效：
  聊天视图本身每 100 个 delta 最多 2 次 body 求值，侧栏 0 次。
- **守卫**：回归用例 14；`ChatRenderBudgetTests`；待建：侧栏行的 `RenderProbe` 计数。
- **归属**：domain · LiveTurnModel（修订 1，#91）。

### M11 冷启动与回前台首帧（补充）

- **定义**：任何时候界面上都应有内容或明确的加载状态，不出现空白帧。
- **规则**：
  - 回前台：保留旧快照，新数据到了按并集合并替换，失败也不清空（stale-while-revalidate）；到内容可见 ≤300 ms，空白帧 0 个。
  - 冷启动：会话同步创建并进入 `restoring`，首帧显示缓存（`HCStateCache`），零次 `.id` 重挂（修订 1 条目 6.10）。
  - 只有账号切换和 401 可以清空数据。
- **守卫**：回归用例 10、11；修订 1 的证据测试 `testBackToListAndReopenAfterLiveResumeKeepsContentVisible` 连续 10 次通过；
  待建：回前台首帧时间的 `os_signpost` 区间。
- **归属**：foundation · SyncCoordinator（#80、#109）；domain · 本地真相源（#113）。

### M12 图片下采样（补充）

- **定义**：解码到显示需要的尺寸，不解码原图。
- **规则**：缩略图用 `CGImageSourceCreateThumbnailAtIndex` 按显示像素（点数 × scale）下采样，在主线程外解码；
  列表里不出现 `UIImage(data:)` 解码原图。
- **守卫**：待建：静态检查 `Sources/` 中的 `UIImage(data:` 用法。
- **归属**：ui · 聊天媒体（#84 拆分后的媒体组件）。

---

## 三、状态连续性层

### S1 滚动锚定

- **定义**：上方或下方插入内容时，用户正在看的那一行不动。
- **规则**：加载更早消息（`prependOlder`）后可见首行位移 ≤1 pt；阅读中（不贴底）有新消息到来时可见首行不动，
  只显示未读计数；行高变化（展开、图片加载、Markdown 封闭）后由滚动控制器按意图重新定位（`repinAfterMeasurement`）。
- **守卫**：回归用例 16、17；待建：prepend 前后可见首行 id 和偏移的 UI 测试。
- **归属**：ui · ChatScrollController 滚动意图（#84）。

### S2 滚动位置恢复

- **定义**：离开再回来（切会话、切后台、冷启动），回到原来读到的地方。
- **规则**：按会话记住阅读锚点（消息 id + 相对偏移），首帧就落在锚点，不允许先显示底部再跳（#53）；
  锚点失效时回到最新消息。
- **守卫**：回归用例 16；待建：首帧截图断言（#53）。
- **归属**：ui · ChatScrollController（#84 的 `restoreAnchor` 意图）。

### S3 状态持久化

- **定义**：用户投入过的东西（草稿、未发送消息、阅读位置、选择）在进程被杀后仍在。
- **规则**：草稿、发件箱、阅读锚点、当前选中会话写盘；进入后台前同步落盘关键项（发件箱在发请求前落盘）；
  持久化格式向后兼容（开发规范 §2.6）。
- **守卫**：回归用例 19、20；发件箱单测。
- **归属**：domain · 本地真相源（#113）、PreferencesStore（#102）。

### S4 状态恢复

- **定义**：启动后回到上次的界面层级，而不只是数据。
- **规则**：恢复选中的工作区、会话和导航层级；恢复期间界面处于 `restoring`，用缓存渲染，不显示空状态或登录页。
- **守卫**：回归用例 11。
- **归属**：foundation · AccountSession（#82）、Shell 路由（#103）。

### S5 焦点管理

- **定义**：焦点落在用户下一步最可能操作的地方，且不抢焦点。
- **规则**：新建会话后输入框获得焦点；发送后焦点留在输入框；弹窗关闭后焦点回到触发它的控件；
  恢复、刷新、流式输出从不移动焦点或收起键盘。
- **守卫**：评审；待建：VoiceOver 焦点 UI 测试。
- **归属**：ui · 各 feature。

### S6 任务恢复延迟

- **定义**：被打断的任务（发送、上传、加载）在条件恢复后自动继续，用户不用重来。
- **规则**：网络恢复或回前台后，发件箱按原幂等 id 续发；超出服务端 24 小时去重窗口的条目不静默重放，需要用户确认；
  重连退避在回前台或网络恢复时清零（修订 1 条目 2.4：16 s 的退避在 0 s 内重连）。
- **守卫**：`ReconnectPlan` 单测；发件箱单测。
- **归属**：foundation · SyncCoordinator（#80、#109）。

---

## 四、同步与数据层

### D1 本地优先

- **定义**：界面读本地，网络只负责让本地变新。
- **规则**：View 不直接调 API（仓库 CLAUDE.md）；所有读路径从 Store 的内存或磁盘快照取数；
  目标是按账号一个 SQLite 文件作为唯一本地真相源。
- **守卫**：`ci/check_architecture_guards.sh`（View 层不 import 网络层、AppStore 冻结）。
- **归属**：domain · 本地真相源（#113）。

### D2 离线优先

- **定义**：没有网络时能看、能写、能排队，联网后自动同步。
- **规则**：离线冷启动进入认证中而不是登录页；离线时可浏览缓存、编辑草稿、把消息放进发件箱；
  离线状态用横幅表达，不清空内容。
- **守卫**：回归用例 9、11。
- **归属**：foundation · SyncCoordinator（#80）。

### D3 幂等

- **定义**：同一个请求重复执行，结果和执行一次相同。
- **规则**：每条发送有客户端生成的 `clientMessageId`，发请求前持久化，重试沿用；服务端去重窗口 24 小时；
  事件按 seq 分为已应用、连续、gap 三类，已应用的直接丢弃（修订 1，#111）。
- **守卫**：发件箱单测；`EventRouter` 单测（#111）。
- **归属**：domain · EventRouter（#111）、ChatStore（#91）。

### D4 竞态

- **定义**：异步结果回来时，世界可能已经变了；过期结果不能写回。
- **规则**：每个异步写入带代次或 streamId 纪元校验（#120），不匹配就丢弃；同一数据域同时最多一个在途请求，
  新请求取消旧请求；退出登录取消所有在途任务。
- **守卫**：回归用例 8、12、13。
- **归属**：foundation · AccountSession（#82，用作用域取代代次检查）、EventRouter（#111）。

### D5 最终一致

- **定义**：允许短暂不一致，但保证收敛；收敛过程中不出现倒退。
- **规则**：服务端为准；合并用并集和版本比较，不用「整体替换」；本地乐观值在服务端确认或否定后收敛；
  每个数据域恢复时最多 1 次 REST。
- **守卫**：回归用例 10、18。
- **归属**：domain · 各领域 Store（#91、#92）。

### D6 有限状态机

- **定义**：状态的组合是枚举出来的，不是一组布尔值拼出来的。
- **规则**：连接、恢复、发送、滚动意图、列表加载各用一个枚举表达，转换写成纯函数并单测
  （`ReconnectPlan`、`HCChatScrollPolicy`、`SessionFeedLoadState` 是范例）；新增的二值组合（如
  `isSending && isWaitingAutoRetry`）应改为枚举。
- **守卫**：纯函数单测；评审。
- **归属**：foundation（#109）、ui（#84）。

### D7 单一写者与单一真相源（补充）

- **定义**：每份状态只有一个地方写，一个地方存。
- **规则**：实时事件只经 EventRouter 写入，先应用后推进游标；前后台只经 SyncCoordinator，只有 App 根部观察
  `scenePhase`；其他视图要「回前台做点什么」，订阅 SyncCoordinator 发出的阶段，不自己观察 `scenePhase`。
- **守卫**：待建：`check_architecture_guards.sh` 限制 `@Environment(\.scenePhase)` 只出现在 App 根部；回归用例 10。
- **归属**：foundation · SyncCoordinator（#80）、EventRouter（#111）。

### D8 取消传播（补充）

- **定义**：上层不再需要结果时，下层的工作一起停下。
- **规则**：用结构化并发（`async let`、`TaskGroup`、`.task(id:)`），不用 `Task.detached`，除非明确需要脱离；
  切会话、离开页面、退出登录时取消相关请求；`Task.sleep` 后必须检查 `Task.isCancelled`。
- **守卫**：回归用例 8；待建：`Task.detached` 数量基线检查。
- **归属**：foundation · AccountSession（#82）。

### D9 超时与指数退避加抖动（补充）

- **定义**：每个等待都有上限；失败后的重试间隔指数增长并带随机抖动，避免一起重连。
- **规则**：REST 单请求超时 GET 20 s、写操作 30 s，资源总超时 60 s；WebSocket 重连 1、2、4、8、16 s 封顶，
  每次乘以 [0.5, 1.0] 的随机系数；发件箱自动重试有次数上限，用完转为「失败，可重试」。
  回前台和网络恢复时退避清零（修订 1 条目 2.4）。
- **守卫**：`HappyClawWebSocket` 退避单测，含 `retryBackoffJitterStaysWithinBounds` 校验抖动范围。
- **归属**：foundation · HTTPTransport（#81）。

---

## 五、降级层

### G1 优雅降级

- **定义**：部分能力失效时，其余部分照常工作，并告诉用户缺了什么。
- **规则**：单个数据域失败只影响它自己的区块（在原位显示失败可重试），不清空其他内容，也不改写全局错误；
  服务端不支持的接口（如会话 hydrate）回退到旧路径；未知枚举值和缺失字段走兜底（回归用例 15）。
- **守卫**：回归用例 9、15。
- **归属**：domain · 各领域 Store。

### G2 渐进增强

- **定义**：新系统能力有就用，没有也能完整工作。
- **规则**：iOS 26 的 Liquid Glass、zoom 转场等用 `#available` 包裹并提供等价的旧实现（`hcGlassMorphID` 是范例）；
  依赖服务端新能力的功能先探测再启用。
- **守卫**：`Xcode 27 Build` 的最低版本目标编译。
- **归属**：ui · DesignSystem。

### G3 可观测性（补充）

- **定义**：问题发生时，能从日志和打点里知道发生了什么，而不是靠复现。
- **规则**：恢复、重连、发件箱重试、滚动恢复每次都写一条结构化日志（`Logger`，子系统 `io.happyclaw.*`，
  不含用户内容）；关键交互有 `os_signpost` 区间；DEBUG 计数器（`RenderProbe`、`ResumeCountProbe`）只编译进 Debug。
- **守卫**：Diagnostics 包（#129）；`ci/run_ios_smoke_and_audit.sh` 的审计摘要。
- **归属**：foundation · Diagnostics。

---

## 总表

| 编号 | 原则 | 层 | 机制 | issue | 守卫 |
|---|---|---|---|---|---|
| I1 | 触摸容差 | 交互 | ≥44 pt 命中区，`contentShape` | #103 | 待建：可访问性审计 hitRegion |
| I2 | 滞回 | 交互 | `HCChatScrollPolicy` 14/80/150 pt | #84 | 策略单测；回归 17 |
| I3 | 输入缓冲 | 交互 | 跟进队列，失败回填输入框 | #91 | 回归 20 |
| I4 | 手势消歧 | 交互 | `HCSwipeToQuotePolicy` 1.5 比例 / 10 pt | #84 | 策略单测；滚动性能 UI 测试 |
| I5 | 指针捕获 | 交互 | 开始时判定一次，写进 `@GestureState` | #84 | 策略单测；待建：反向 UI 测试 |
| I6 | 指针取消 | 交互 | `@GestureState`，取消不触发动作 | #84 | 待建：手势基线、切后台 UI 测试 |
| I7 | 触觉反馈 | 交互 | 只经 `HCHaptics`，与视觉同帧，预热 | DesignSystem | Guard 9；待建：预热单测 |
| I8 | 惯性滚动 | 交互 | 用户滚动时不程序化滚动 | #84 | 滚动性能 UI 测试；回归 17 |
| I9 | 滚动吸附 | 交互 | 锚点顶对齐，容差 30 pt | #84 | 回归 16 |
| I10 | 橡皮筋 | 交互 | `dampedOffset`，上限 68 pt | #84 | 策略单测 |
| I11 | 悬停意图 | 交互 | `hcHoverIntent` 150/100 ms | #103 | 待建：禁止散落 `.onHover` |
| I12 | 防重复点击（补充） | 交互 | `isSending` 闸 + 幂等 id | #91 | 回归 20 |
| I13 | 键盘避让（补充） | 交互 | safe area + `keyboardShown` 意图 | #84 | 待建 |
| I14 | 可访问性（补充） | 交互 | 语义字号、label、`HCMotion.resolve` | #102 | 待建：可访问性审计 |
| M1 | 感知延迟 | 动效 | 先反馈后网络，≤100 ms | #91 #92 | `HCInteractionTiming` |
| M2 | 帧间隔稳定 | 动效 | body 不计算，≤8 ms/帧 | #92 #121 #114 | 滚动性能 UI 测试；RenderProbe |
| M3 | 弹簧动画 | 动效 | `HCMotion` token，可打断处只用弹簧 | DesignSystem | Guard 8 |
| M4 | 可中断动画 | 动效 | 状态驱动，不 sleep / asyncAfter 串接 | #84 | 待建：asyncAfter 基线 |
| M5 | 速度连续 | 动效 | `gestureSettle` 接归一化末速度 | #84 | 待建：归一化单测（未落地） |
| M6 | 对象恒常 | 动效 | 稳定 id，不整块 `.id` 重建 | #84 #91 | 回归 10 |
| M7 | 空间连续 | 动效 | 系统转场、zoom | #103 | 评审 |
| M8 | 乐观更新 | 动效 | 先改本地，失败回滚 | #91 #92 | 回归 18、20 |
| M9 | 渐进式渲染 | 动效 | 先缓存后网络，封闭块不重算 | #114 | ChatRenderBudgetTests |
| M10 | 背压与按帧合批（补充） | 动效 | delta 合批，侧栏 0 求值 | #91 | 回归 14；RenderProbe |
| M11 | 冷启动与回前台首帧（补充） | 动效 | stale-while-revalidate，≤300 ms | #80 #109 #113 | 回归 10、11；修订 1 证据测试 |
| M12 | 图片下采样（补充） | 动效 | ImageIO 缩略图 | #84 | 待建 |
| S1 | 滚动锚定 | 状态 | `prependOlder`、`repinAfterMeasurement` | #84 | 回归 16、17 |
| S2 | 滚动位置恢复 | 状态 | 首帧落锚点 | #84 #53 | 回归 16；待建首帧截图 |
| S3 | 状态持久化 | 状态 | 草稿、发件箱、锚点落盘 | #113 #102 | 回归 19、20 |
| S4 | 状态恢复 | 状态 | `restoring` + 缓存 | #82 #103 | 回归 11 |
| S5 | 焦点管理 | 状态 | 不抢焦点 | 各 feature | 评审 |
| S6 | 任务恢复延迟 | 状态 | 发件箱续发，退避清零 | #80 #109 | ReconnectPlan 单测 |
| D1 | 本地优先 | 同步 | View 只读 Store | #113 | 架构守卫 |
| D2 | 离线优先 | 同步 | 缓存 + 发件箱 | #80 | 回归 9、11 |
| D3 | 幂等 | 同步 | `clientMessageId`，seq 三分类 | #91 #111 | 发件箱单测 |
| D4 | 竞态 | 同步 | 代次 / streamId 纪元 | #82 #111 #120 | 回归 8、12、13 |
| D5 | 最终一致 | 同步 | 并集合并，服务端为准 | #91 #92 | 回归 10、18 |
| D6 | 有限状态机 | 同步 | 枚举 + 纯函数转换 | #109 #84 | 纯函数单测 |
| D7 | 单一写者（补充） | 同步 | EventRouter、SyncCoordinator | #80 #111 | 待建：`scenePhase` 守卫 |
| D8 | 取消传播（补充） | 同步 | 结构化并发 | #82 | 回归 8 |
| D9 | 超时与退避抖动（补充） | 同步 | 20/30/60 s，退避带抖动 | #81 | `retryBackoffJitterStaysWithinBounds` |
| G1 | 优雅降级 | 降级 | 按区块失败 | 各 Store | 回归 9、15 |
| G2 | 渐进增强 | 降级 | `#available` 包裹 | DesignSystem | 最低版本编译 |
| G3 | 可观测性（补充） | 降级 | Logger + signpost | Diagnostics | 冒烟审计摘要 |
