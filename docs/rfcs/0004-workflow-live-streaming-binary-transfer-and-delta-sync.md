# RFC-0004: Workflow 实时流式展示、二进制分片传输与增量同步协议

- **状态**：Proposed
- **关联 Issue**：待建（衔接 RFC-0001 架构分层与 RFC-0003 120Hz 渲染隔离）
- **作者**：@flipped0119
- **日期**：2026-12-26
- **代码基线**：`happyclaw-apple main @ c982bc9`（对照 `happyclaw` 服务端 `shared/stream-event.ts`、`src/web.ts`、`src/routes/files.ts`、`src/http-etag.ts`）

---

## 1. 背景与问题证据

在 RFC-0001（单写者 SQLite `EventRouter` / `LocalStore`、`AccountSession` / `SceneSession`、`SyncCoordinator`）与 RFC-0003（`LiveTurnCell` 窄切片观测、120Hz 流畅度与 HIG 守卫）落地之后，HappyClaw Apple 的聊天主链路已具备良好的渲染与重连基础。但对照 HappyClaw 服务端持续演进的能力以及同类原生客户端（`yetone/alma` 的 G161 二进制直传、PM-496 大文件分片断点续传、`ChatVideoCard` 本地缓存复用、`DeltaAccumulator` / `HerdrSnapshotDelta` 增量补丁、`GapResync` 退避补偿与 `contextimages` 上下文图片治理）逐项核查当前源码，仍有 **3 组跨协议与客户端的工程缺口** 亟待系统化闭环：

### 1.1 模块 A — Claude Code `Workflow` 仅支持已落盘历史，流式阶段完全丢失

- **已落盘历史已支持**：
  - `Packages/HappyClawKit/Sources/HappyClawKit/ChatMessage.swift:25,45,129` 已定义并解码 `ChatMessage.workflowRuns: [WorkflowRunSnapshot]?`（JSON 键 `workflow_runs`）。
  - `Packages/HappyClawKit/Sources/HappyClawKit/PasskeyAndPush.swift:99-237` 已定义 `WorkflowPhaseSnapshot`、`WorkflowAgentSnapshot`、`WorkflowRunSnapshot`。
  - `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Messages/ChatMessageRow.swift:169-171` 与 `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Trace/TurnTraceDisclosures.swift:502-567` 已实现 `WorkflowSubagentRunsView`（复用 `HappyClawDesignSystem` 的 `HCTaskRows` / `HCTaskItem`）渲染已落盘的阶段与子代理统计。
- **实时流式链路完全丢弃**：
  - 服务端 `shared/stream-event.ts:54-97,407-428` 已在 `StreamEvent` 上输出 `taskType`、`workflowName`、`workflowRun`、`taskPatch`、`lastToolName`、`sdkTaskUsage`，且 `src/web.ts` 中的 `updateSnapshotTask` 与 `buildStreamSnapshot` 会在 `stream_snapshot.snapshot.taskStates` 中实时增量归并 `workflowRun`（保留非空 `phases`/`agents`、随 `task_progress` 累加 `sdkTaskUsage`、随 `task_notification` 写终态与 `completedAt`）。
  - 反观 Apple 端：
    1. `StreamEventPayload`（`Packages/HappyClawKit/Sources/HappyClawKit/StreamSteps.swift:456-530`）未声明 `taskType`、`workflowName`、`workflowRun`、`taskPatch`、`lastToolName`、`sdkTaskUsage`；
    2. `HappyClawWebSocketClient.parseFrame`（`Packages/HappyClawKit/Sources/HappyClawKit/HappyClawWebSocket+Frames.swift:201-246`）对 `stream_event` 直接忽略上述字段；
    3. `StreamSnapshotPayload`（`Packages/HappyClawKit/Sources/HappyClawKit/Models.swift:575-613`）与 `parseFrame` 的 `stream_snapshot` 分支（`HappyClawWebSocket+Frames.swift:284-336`）完全不解析 `snapshot.taskStates`；
    4. `StreamTurnReducer`（`Packages/HappyClawKit/Sources/HappyClawKit/StreamTurnReducer.swift`）无 `workflowRuns` 状态，导致 `StreamingTurnRow`（`Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Trace/StreamingTurnRow.swift`）在多阶段 Workflow 运行期间只能看到扁平的通用 `task` 步骤，直到整轮结束后才突然闪现完整 Workflow 卡片，与 Web 体验割裂且断线重连后无法恢复进度。

### 1.2 模块 B — 内联 Base64 与整包内存缓冲造成大包膨胀与 OOM 风险

- **聊天图片 Base64 内联膨胀**：
  - `HCComposerImagePastePolicy.maxAttachments = 10`（`Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Composer/HCComposerImagePaste.swift:15`），`ChatImageCodec.makeOutgoingAttachment`（`Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/ChatMediaSupport.swift:44-73`）把每张最高 4 MB 的图片编码成 Base64 字符串装进 `OutgoingImageAttachment.data`（`Packages/HappyClawKit/Sources/HappyClawKit/Models.swift:353-390`）。
  - `HappyClawAPIClient.sendMessage`（`Packages/HappyClawKit/Sources/HappyClawKit/HappyClawAPIClient.swift:529-570`）把最多 10 张图片的 Base64 拼入单次 `POST /api/messages` JSON 请求体，体积直接膨胀 ~33%（极端可达 >53 MB JSON），在 `JSONEncoder` + `URLRequest.httpBody` 中产生双倍堆拷贝，既无上传进度也无法断点续传，弱网下 450 ms 后单次重试会整包重传。
- **工作区文件上传整包常驻内存**：
  - `WorkspaceFilesBrowserSheet.handleImportedFile`（`Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Workspaces/WorkspaceFilesBrowserSheet.swift:468-514`）先用 `Data(contentsOf: url)` 把整文件读入内存，再传入 `HappyClawAPIClient.uploadWorkspaceFile`（`HappyClawAPIClient.swift:627-682`），后者又新建一个 `var body = Data()` 把整文件 `body.append(data)` 拼进 `multipart/form-data` 请求体。
  - 实测 50 MB 文件上传峰值内存 ≥ 100 MB（2× 文件体积），硬卡 50 MB 上限，无分片、无断点续传、无字节级进度回调。
- **大文件下载与预览无流式落盘、缺 ETag 条件缓存与视频内联播放**：
  - `HappyClawAPIClient.downloadWorkspaceFile`（`Packages/HappyClawKit/Sources/HappyClawKit/ReviewAPI.swift:82-101`）经 `HTTPTransport.send`（`URLSession.data(for:)`）把整文件读进 `Data`，再由 `AppStore+Review.downloadReviewFile`（`Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppStore+Review.swift:46-57`）经 `ShareFiles.write` 写盘；大视频/大 PDF/归档下载存在 iOS Jetsam 内存尖峰风险。
  - `downloadWorkspaceFile` 硬编码 `.reloadIgnoringLocalCacheData` 且不携带 `If-None-Match`，而服务端 `src/routes/files.ts` 已在 `/files/preview`（以及后续对齐的 `/files/download`）上实现基于内容哈希/mtime 的 `ETag` 与 `304 Not Modified`，重复预览/下载浪费公网带宽。
  - `WorkspaceFileKind`（`Packages/HappyClawCore/Sources/HappyClawCore/ReviewLogic.swift:17-18`）将 `mp4`/`mov`/`m4v` 归入 `.quickLook`，聊天中每次查看视频均走临时 QuickLook 导出链路，缺乏原生视频预览卡片与 ETag 校验的本地 URL 缓存复用。

### 1.3 模块 C — WS 重连冗余推送、单会话缺口恢复与上下文图片黑盒

- **WS 重连 `stream_snapshot` 重复与后台会话广播冗余**：
  - 当前 `HappyClawWebSocketClient.makeWebSocketURL()`（`Packages/HappyClawKit/Sources/HappyClawKit/HappyClawWebSocket.swift:589-612`）仅携带 `afterSeq` 与 `streamId`，未告知服务端当前可见的 `activeChatJid`；`EventTransportConnection`（`Packages/HappyClawKit/Sources/HappyClawKit/Transports.swift:67-73`）仅有 `receive()`/`sendPing()`/`probePing()`，尚无上行 JSON 控制帧发送能力。
  - 服务端 `src/web.ts:1699-1751` 在每次连接建立后无条件遍历 `streamingSnapshots` 推送该用户全部活跃会话的完整 `stream_snapshot`——即使 `ws_resume_ack` 已确认 `gap: false` 无损续传，移动端仍会重复接收全量快照；多会话并发运行时还会收到非当前会话的完整快照。
- **单会话流式/增量缺口缺乏细粒度退避补偿**：
  - `EventRouter`（`Packages/HappyClawSession/Sources/HappyClawSession/EventRouter.swift:179-263`）一旦发现序号跳变或 `ws_resume_ack.gap == true`，立即通过 `SyncCoordinator` 触发全量 `HCSyncDomain.all` 拉取；对单会话流式卡顿（例如 `active_run_snapshot` 显示运行中但未收到 `stream_snapshot` 或长时间无增量）尚无按会话粒度的定向 `request_stream_snapshot` 与指数退避重同步（`3s → 60s`）。
- **会话列表与运行态仍以全量快照刷新为主**：
  - 每次全量 `resync` 需重新拉取工作区与分页会话列表，缺少类似 Alma `HerdrSnapshotDelta` 的紧凑增量协议来仅同步变更字段与有序集合 upsert/remove。
- **上下文窗口图片占用不可见、不可剔除**：
  - `ContextUsage`（`Packages/HappyClawKit/Sources/HappyClawKit/Models.swift:625-645`）仅有 `usedTokens`、`contextWindow`、`percentage`、`model`、`updatedAt`；`SessionInspectorView`（`Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/SessionInspectorView.swift:74-95`）只能展示总进度条。多轮发图后用户无法得知哪些历史图片正在消耗上下文窗口，也无法像 Alma `contextimages` 那样选择性将单张历史图片排除出后续模型上下文。

---

## 2. 目标与非目标

### 目标

1. **模块 A（Workflow 实时流式）**：
   - 在 `HappyClawKit` 与 `StreamTurnReducer` 中完整对齐服务端 `WorkflowRunSnapshot` 实时流式投影与 `stream_snapshot.taskStates` 断线重连恢复，做到与 Web 语义一致。
   - 在 `StreamingTurnRow` 中以 `Equatable` 叶子视图呈现实时 Workflow 阶段、并发子代理状态、工具调用与 token 统计，100 次 `text_delta` / `thinking_delta` 不触发未变化 Workflow 行的重排，满足 RFC-0003 120Hz 帧预算与全平台（iPhone / iPad / iPhone Duo / macOS）HIG 规范。
2. **模块 B（二进制与分片传输）**：
   - 聊天图片/小文件（`≤ 8 MB`）走二进制直传 `POST /api/attachments/upload`，`POST /api/messages` 改传轻量 `ref`，消除 33% Base64 膨胀与双倍 JSON 内存拷贝。
   - 大文件（`> 8 MB`）走 `FileHandle` 流式分片断点续传（`POST /api/attachments/chunk` + `409` offset 续传 + `POST /api/attachments/chunk/finish`），上传峰值内存控制在 **`≤ 16 MB`**（单分片 + 少量元数据），突破 50 MB 内存限制并暴露真实字节进度与取消能力。
   - 下载与预览接入 `URLSession.download(for:)` 磁盘直写、`ETag`/`If-None-Match` (`304`) 条件缓存，以及原生聊天视频卡片（`ChatVideoCard`）与本地缓存 URL 复用。
   - 对未升级的旧版服务端实现**零配置自动能力探测与静默降级**（回退至既有 Base64 发送与 multipart 上传）。
3. **模块 C（增量同步与上下文瘦身）**：
   - WS 握手支持 `activeChatJid` 与上行控制帧 `set_active_chat` / `request_stream_snapshot`，配合服务端在 `gap: false` 无损恢复时跳过重复 `stream_snapshot` 推送；引入单会话 `GapResync` 退避器（`3s → 60s`）。
   - 定义 Phase 3 会话列表/运行态紧凑增量同步协议（`HerdrSnapshotDelta` 模式）及纯函数归并器，作为可协商的协议演进基线。
   - 扩展 `ContextUsage` 与 `SessionInspectorView` / 聊天上下文弹窗，支持能力门控下的上下文图片列表展示与单张图片选择性排除/恢复。

### 非目标

- **不打破 RFC-0001 的分层冻结规则**：绝不向 `AppStore*.swift` 新增任何属性或方法；新账号级状态一律落入 `AccountSession` 所属领域 Store 或协调器，重连/同步逻辑全部归口 `SyncCoordinator` / `EventRouter`。
- **不将 Web 端完整后台任务管理面板（如终端管理、MCP/Skill 配置）搬进移动端**：延续 `ARCHITECTURE.md §1` 的「随身核心」边界，移动端只承接实时对话流中的 Workflow 进度、文件收发与上下文管理。
- **不引入第三方网络或视频播放库**（如 Alamofire、Kingfisher、VLCKit）：全链路使用 Apple 原生 `URLSession`、`FileHandle`、`CryptoKit`、`ImageIO`、`AVFoundation` / `AVKit`。
- **不抢占 RFC-0002**：APNs 推送、Live Activity 与 Watch 回归仍归 RFC-0002。

---

## 3. 设计方案

三个模块共享「能力协商优先、无新依赖破界、旧服务端可降级」的统一架构原则。各模块在包结构中的落点严格遵循 `ARCHITECTURE.md §3-§4`：

```mermaid
flowchart TB
    subgraph Kit["HappyClawKit (无 SwiftUI)"]
        WM["WorkflowStreamingModels.swift\nSDKTaskUsage / StreamTaskPatch / StreamSnapshotTaskState"]
        SR["StreamTurnReducer + StreamSteps\nworkflowRuns 增量归并 + snapshot 恢复"]
        AT["AttachmentTransferAPI.swift\n/attachments/upload & /chunk & /finish\n+ URLSession streaming download + ETag"]
        WS["HappyClawWebSocket + Control Frames\nactiveChatJid / set_active_chat / request_stream_snapshot"]
        SC["ServerCapabilities\nbinary_attachments / chunked_upload / ws_active_chat / session_delta / context_images"]
    end

    subgraph Core["HappyClawCore (无 SwiftUI)"]
        GR["GapResyncPolicy.swift\n3s → 60s 指数退避 + 抖动策略"]
        SD["SessionDeltaReducer.swift\nHerdrSnapshotDelta 纯归并器"]
        TC["FileTransferDiskCachePolicy.swift\nLRU + ETag 索引纯策略"]
    end

    subgraph Session["HappyClawSession (无 UI / 无 #if os)"]
        ER["EventRouter\n单会话缺口检测 + 路由控制帧触发"]
        SY["SyncCoordinator\nactiveChatJid 同步 + 单会话 GapResync 调度"]
    end

    subgraph Features["HappyClawFeatures (UI + AccountSession 领域协调器)"]
        LT["LiveTurnCell.workflowRuns\n+ StreamingWorkflowRunsView (Equatable 叶子)"]
        FTC["FileTransferCoordinator (AccountSession)\n队列 / 分片进度 / 取消 / 断点续传 / 磁盘缓存"]
        VC["ChatVideoCard + AVKit 播放器\n复用 ETag 本地 URL"]
        CI["ContextImagesSection\nSessionInspectorView + 弹窗图片排除"]
    end

    Kit --> Core --> Session --> Features
```

---

### 3.1 模块 A — Claude Code `Workflow` 实时流式展示

#### A.1 数据模型扩展（`HappyClawKit`，全向后兼容）

为遵守单文件 ≤ 800 行规则，新增 `Packages/HappyClawKit/Sources/HappyClawKit/WorkflowStreamingModels.swift`（不引入 SwiftUI）：

1. **补齐 `WorkflowAgentSnapshot` 与 `WorkflowRunSnapshot` 可选字段**（`PasskeyAndPush.swift` 保持 `try? decodeIfPresent` 损失容忍）：
   - `WorkflowAgentSnapshot` 新增可选字段：`fallbackModel: String?`、`queuedAt: TimeInterval?`、`startedAt: TimeInterval?`、`completedAt: TimeInterval?`、`attempt: Int?`、`promptPreview: String?`（与 `shared/stream-event.ts:60-80` 一致）。
   - `WorkflowRunSnapshot` 新增可选字段：`startTime: TimeInterval?`、`completedAt: TimeInterval?`（保留既有全部字段与默认值，旧缓存和旧服务端 JSON 无损解码）。
2. **新增流式任务辅助类型**：
   ```swift
   public struct SDKTaskUsage: Codable, Sendable, Equatable {
       public let totalTokens: Int
       public let toolUses: Int
       public let durationMs: Int
   }

   public struct StreamTaskPatch: Codable, Sendable, Equatable {
       public let status: String?
       public let description: String?
       public let endTime: TimeInterval?       // CodingKey: end_time
       public let totalPausedMs: Int?          // CodingKey: total_paused_ms
       public let error: String?
       public let isBackgrounded: Bool?        // CodingKey: is_backgrounded
   }

   public struct StreamSnapshotTaskState: Codable, Sendable, Equatable, Identifiable {
       public let id: String
       public let title: String
       public let status: String
       public let subagentType: String?
       public let taskType: String?
       public let workflowName: String?
       public let workflowRun: WorkflowRunSnapshot?
       public let usage: SDKTaskUsage?
       public let latestSummary: String?
       public let lastToolName: String?
       public let updatedAt: TimeInterval?
   }
   ```
3. **扩展 `StreamEventPayload`（`StreamSteps.swift`）与 `StreamSnapshotPayload`（`Models.swift`）**：
   - `StreamEventPayload` 新增可选属性（默认 `nil`，不破坏现有调用点与测试）：
     `taskType: String?`、`workflowName: String?`、`workflowRun: WorkflowRunSnapshot?`、`taskPatch: StreamTaskPatch?`、`lastToolName: String?`、`sdkTaskUsage: SDKTaskUsage?`。
   - `StreamSnapshotPayload` 新增 `taskStates: [String: StreamSnapshotTaskState] = [:]`（与服务端 `src/web.ts:3465` 键名 `taskStates` 对齐）。
   - `HappyClawWebSocketClient.parseFrame`（`HappyClawWebSocket+Frames.swift`）在 `stream_event` 分支使用既有 `decode(_:as:)` 解析 `workflowRun`、`taskPatch`、`sdkTaskUsage` 及标量字段；在 `stream_snapshot` 分支以单条目容错遍历 `snap["taskStates"] as? [String: Any]`（禁止 `Dictionary(uniqueKeysWithValues:)`，坏条目记 `HCDiagnosticSink` 并跳过，不丢弃整个快照）。

#### A.2 `StreamTurnReducer` 实时 Workflow 归并状态机

在 `Packages/HappyClawKit/Sources/HappyClawKit/StreamTurnReducer.swift` 中新增：
- `public private(set) var workflowRuns: [WorkflowRunSnapshot] = []`（按首次出现顺序保序，避免字典遍历顺序抖动导致 SwiftUI 列表跳动）。
- 仅主链路任务事件及带 `workflowRun` / `taskType == "local_workflow"` 的 `task_start` / `task_progress` / `task_updated` / `task_notification` 驱动 `mergeWorkflowRun(from:nowMs:)`，归并语义与服务端 `src/web.ts:3280-3385` `updateSnapshotTask` 保持 **1:1 一致**：
  1. **键定位**：`taskId = event.workflowRun?.taskId ?? event.taskId ?? event.toolUseId`；若 `taskId` 为空则忽略。
  2. **增量合并 `event.workflowRun`**：
     - 若已有同 `taskId` 记录：合并标量字段（新值非 `nil` 覆盖旧值，非空 `summary` 覆盖旧值）；`phases` 与 `agents` 采用「新数组非空则替换，为空则保留已有数组」策略（防止仅上报进度摘要的增量清空已有阶段/子代理树）。
     - 若尚无记录：直接追加到 `workflowRuns`。
  3. **`task_progress` 累加指标**：若该 `taskId` 已存在 `workflowRun` 且携带 `event.sdkTaskUsage`，原地更新 `status = "running"`、`totalTokens = usage.totalTokens`、`totalToolCalls = usage.toolUses`、`durationMs = usage.durationMs`。
  4. **`task_updated` / `task_notification` 终态收敛**：
     - `task_updated` 的 `taskPatch.status`：`"completed"` → `"completed"`；`"killed"` / `"stopped"` → `"stopped"`；`"failed"` / `"aborted"` → `"failed"`。
     - `task_notification` 的 `event.taskStatus`：`"completed"` → `"completed"`；`"stopped"` / `"killed"` → `"stopped"`；其余 → `"failed"`；并补填 `completedAt = existing.completedAt ?? nowMs`。
  5. **`applySnapshot(_:startedAt:nowMs:)` 恢复**：
     - 遍历 `snapshot.taskStates.values`（按 `workflowRun.startTime ?? task.updatedAt ?? 0` 升序、`id` 兜底排序以保证确定性），抽取所有带 `workflowRun` 的条目按同一合并规则写入 `workflowRuns`；已存在更完整 `phases`/`agents` 时不回退。
  6. **`freezeForInterrupt(at:)` 与 `finish(at:)` 与 `reset()`**：
     - `freezeForInterrupt` 将所有仍为 `"running"` 的 `workflowRuns` 收敛为 `status = "stopped"`、`completedAt = nowMs`（并把其中 `"running"`/`"queued"` 子代理收敛为 `"stopped"`），冻结期间忽略迟到增量。
     - `finish` 将残留 `"running"` 条目收敛为 `"completed"`；`reset` 清空 `workflowRuns`。
  7. **`shouldDisplayLiveTurn`**：扩展为 `isStreaming || (isInterrupted && (!partialText.isEmpty || !steps.isEmpty || !workflowRuns.isEmpty))`。
  8. **去重避免双重卡片**：当 `task_start` / `task_notification` 对应条目已归入 `workflowRuns` 时，`StepsTraceDisclosure` 内的通用 `.task` 行可按 `workflowRunTaskIds` 过滤，避免同一 Workflow 在实时卡片与步骤折叠区重复渲染两次。

#### A.3 120Hz 渲染隔离与多端 UI 适配

- **窄切片观测（`ChatLiveTurnObserver.swift`）**：
  - `LiveTurnCell` 新增 `private(set) var workflowRuns: [WorkflowRunSnapshot]`，在 `update(with:)` 中仅当 `workflowRuns != next.workflowRuns` 时才触发变更发布。
  - `ChatLiveTurnDelta` 新增 `workflowFingerprint: Int`（仅随 `workflowRuns.count`、各 run 状态与 `agents` 数量/状态变化，不随 token/duration 每次微跳变更），让滚动跟随仅在卡片高度可能变化时触发。
- **`Equatable` 叶子视图（新文件 `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Trace/StreamingWorkflowRunsView.swift`）**：
  - 实现 `struct StreamingWorkflowRunsView: View, Equatable`，接受 `runs: [WorkflowRunSnapshot]` 与 `stateScope: String?`，挂载于 `StreamingTurnRow`（位于 `StepsTraceDisclosure` 与 `StreamRevealText` 之间，与已落盘 `ChatMessageRow` 中 `WorkflowSubagentRunsView` 视觉位置一致，确保流式转落盘零视觉跳变）。
  - 内部复用并抽离公共转换函数 `WorkflowTaskItemMapper.map(_ runs: [WorkflowRunSnapshot]) -> [HCTaskItem]`（放入 `HappyClawCore` 纯函数并单测），由 `WorkflowSubagentRunsView` 与 `StreamingWorkflowRunsView` 共享，彻底消除两处转换漂移。
  - 展示字段对齐 Web：Workflow 名称、总进度条、当前阶段高亮、子代理列表（含 `state`、`lastToolName` / `lastToolSummary`、`toolCalls`、`tokens`、`durationMs` 格式化）、运行中耗时指示。
  - 展开态写入 list-scoped `ChatRowUIStateStore`（键 `part: "workflowRun:\(run.id)"`），确保 `UICollectionView` / `NSTableView` 单元格复用或从流式切到落盘消息行时不丢失用户展开状态。
- **多端 HIG 与守卫合规**：
  - 所有折叠/展开行与操作按钮保证 `minHeight: 44`（`≥ 44×44 pt` 命中区），触觉经 `HCHaptics.selection()`，动画经 `HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)`。
  - 字体一律使用 `.hcFont(...)` / `.hcScaledFont(...)`（禁止硬编码 `.system(size:)`），数字指标带 `.monospacedDigit()`，配色取自 `@Environment(\.hcPalette)` 与 `HappyClawDesignTokens`（不在长文卡片套用 `.hcLiquidGlass`，使用暖纸面 `.hcPaperCard()`）。
  - iPhone 紧凑宽度下将 `tokens` / `toolCalls` / `durationMs` 自动折行或压缩为紧凑次级元信息行；iPad / iPhone Duo 展开态与 macOS 下同排对齐并支持指针悬停高亮；平台判断仅使用 `#if canImport(UIKit)` / `HCPlatform.isMac`，不新增任何 `#if os(`。

---

### 3.2 模块 B — 大包治理与二进制分片文件传输（借鉴 Alma G161 + PM-496）

#### B.1 服务端能力协商与契约

扩展 `ServerCapability`（`Packages/HappyClawKit/Sources/HappyClawKit/ServerCapabilities.swift`）：

```swift
case binaryAttachments = "binary_attachments" // POST /api/attachments/upload + ref-based /api/messages
case chunkedUpload = "chunked_upload"         // POST /api/attachments/chunk + /chunk/finish
case wsActiveChat = "ws_active_chat"          // ?activeChatJid + set_active_chat / request_stream_snapshot
case sessionDelta = "session_delta"           // HerdrSnapshotDelta 增量协议（Phase 3）
case contextImages = "context_images"         // 上下文图片明细与选择性排除
```

> **向前兼容探测**：若服务端尚未在 `/api/auth/me` 或 `/api/capabilities` 显式声明能力，首次尝试新上传端点收到 `404` / `405` / `501` 时，客户端自动记录 5 分钟 TTL 负缓存（复用 `HappyClawAPIClient.undeclaredCapabilitiesTTL`）并透明回退旧端点，对用户无感知且不重复打 404。

##### B.1.1 小文件 / 聊天图片二进制直传（`≤ 8 MB`）

- **端点**：`POST /api/attachments/upload`
- **请求**：
  - `Content-Type: application/octet-stream`（原始二进制字节，零 Base64 膨胀）
  - `X-Filename`: RFC 5987 / percent-encoded 安全文件名（如 `photo%201.jpg`）
  - `X-Mime-Type`: 探测得到的真实 MIME（如 `image/jpeg`、`image/png`、`video/mp4`）
  - `X-Workspace-Jid`: 目标工作区 JID
  - `X-Agent-Id`（可选）：目标会话 ID（worktree 场景定位根目录）
  - `X-Content-Sha256`（可选）：客户端流式预计算哈希，服务端可用于秒传去重与完整性校验
- **响应（`200 OK` / `201 Created`）**：
  ```json
  {
    "ref": "att_9f86d081884c7d65",
    "sha256": "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
    "mimeType": "image/jpeg",
    "size": 1842910,
    "width": 2048,
    "height": 1536,
    "url": "/api/attachments/att_9f86d081884c7d65",
    "thumbUrl": "/api/attachments/att_9f86d081884c7d65/thumb"
  }
  ```
  服务端按内容寻址 `sha256[:16]` 去重存储；相同图片重发或断网重试直接命中幂等返回。

##### B.1.2 大文件流式分片与断点续传（`> 8 MB`）

- **上传流与分片策略**：
  - 阈值：`chunkThresholdBytes = 8 * 1024 * 1024`（8 MB）；分片大小按网络类型自适应：Wi-Fi / 有线 `8 MB`，蜂窝或受限网络 `4 MB`（纯策略放 `HappyClawCore/FileTransferPolicy.swift`）。
  - 客户端生成幂等 `uploadId`（UUIDv4），打开只读 `FileHandle(forReadingFrom: fileURL)`，按 `offset` 循环 `try handle.seek(toOffset: offset)` + `try handle.read(upToCount: chunkSize)`；单次仅在堆上持有 1 个分片（4–8 MB），严禁 `Data(contentsOf:)` 整文件读盘。
- **分片端点**：`POST /api/attachments/chunk`
  - 请求头：
    - `Content-Type: application/octet-stream`
    - `X-Upload-Id: <uploadId>`
    - `X-Offset: <uint64 byte offset>`
    - `X-Total-Size: <uint64 total bytes>`
    - `X-Workspace-Jid: <workspaceJid>`
    - `X-Agent-Id`（可选）
  - 成功响应（`200 OK`）：`{ "uploadId": "...", "receivedBytes": 16777216 }`。
  - **Offset 冲突续传（`409 Conflict`）**：当服务端已落盘偏移量与客户端 `X-Offset` 不一致（如前一片响应在弱网丢失），服务端返回：
    ```json
    { "code": "OFFSET_MISMATCH", "size": 16777216 }
    ```
    客户端读取 `size`（须满足 `0 <= size <= totalSize`），将 `FileHandle` 立即 `seek(toOffset: size)` 从服务端已确认字节继续续传，单次上传最多允许 8 次冲突重对齐，避免死循环。
  - 瞬时网络错误（`URLError` 超时/断连/502/503/504）：按分片指数退避重试（`0.5s → 1s → 2s → 4s`，最多 3 次）；支持 `Task` 取消立即中止在途分片请求。
- **完成合并端点**：`POST /api/attachments/chunk/finish`
  - 请求体（JSON）：
    ```json
    {
      "uploadId": "u_...",
      "filename": "demo-recording.mp4",
      "mimeType": "video/mp4",
      "sha256": "optional-full-sha256",
      "destination": "attachment",
      "workspaceJid": "web:main",
      "agentId": "sess-123",
      "subpath": ""
    }
    ```
  - `destination == "attachment"`：返回与 `/api/attachments/upload` 相同的 `UploadedAttachmentRef`（`{ ref, sha256, mimeType, size, width?, height?, url, thumbUrl? }`）。
  - `destination == "workspace"`：服务端将合并后文件原子移入目标工作区目录（校验路径穿越、配额与 worktree 根），返回 `{ files: [UploadedFileResult] }`，使工作区文件浏览器上传同样获得大文件断点续传与实时进度。

##### B.1.3 聊天消息轻量引用发送（`POST /api/messages`）

- 新增 `OutgoingAttachmentPayload`（在 `HappyClawKit` 新文件 `AttachmentTransferModels.swift`）：
  - 新协议分支（`.ref(OutgoingAttachmentRef)`）：序列化为 `{ "type": "image"|"file"|"video", "ref": "att_...", "mimeType": "...", "name": "...", "size": 1842910, "width": 2048, "height": 1536 }`，单条消息含 10 张图时 `POST /api/messages` 请求体从 **~53 MB 降至 < 2 KB**。
  - 旧服务端兼容分支（`.inlineBase64(OutgoingImageAttachment)`）：当能力未声明或上传返回 404/405/501 时，自动从本地暂存文件读取并在后台队列生成原有 `OutgoingImageAttachment` 走旧路径（超过旧服务端安全大小限制时给出清晰错误提示）。
- `MessageAttachment`（`Packages/HappyClawKit/Sources/HappyClawKit/MessageAttachment.swift`）新增可选字段 `ref: String?`、`sha256: String?`、`width: Int?`、`height: Int?`、`url: String?`、`thumbUrl: String?`（`init(from:)` 全部 `try? decodeIfPresent`），`isImage` 放宽判断：当 `type == "image"` 或 `mimeType` 为 `image/*` 且 `!data.isEmpty || hasOriginal == true || !(ref?.isEmpty ?? true) || !(url?.isEmpty ?? true)` 时均为有效图片；新增 `isVideo` 判断（`type == "video"` 或 `mimeType?.hasPrefix("video/") == true` 或扩展名属于 `mp4`/`mov`/`m4v`）。
- 暂存草稿与 Outbox 瘦身：草稿图片落盘到账号隔离的临时暂存目录（`Application Support/<accountHash>/staged-attachments/<id>`），内存中 `SceneSession` / `MessageOutboxStore` 仅持有文件路径 + 轻量缩略图元数据 + 已上传 `ref`（上传成功后即可复用 `ref` 重试发消息，无需重传二进制）。

#### B.2 传输层流式下载、ETag 条件缓存与原生视频卡片

1. **扩展 `HTTPTransport` 支持流式落盘与进度（`Packages/HappyClawKit/Sources/HappyClawKit/Transports.swift`）**：
   - 新增带默认实现的协议方法：
     ```swift
     public struct TransferProgress: Sendable, Equatable {
         public let completedBytes: Int64
         public let totalBytes: Int64?
     }

     func download(
         _ request: URLRequest,
         onProgress: (@Sendable (TransferProgress) -> Void)?
     ) async throws -> (tempFileURL: URL, response: HTTPURLResponse)
     ```
   - `URLSessionHTTPTransport` 使用 `URLSession.download(for:delegate:)` 直接流式写入系统临时目录，下载任意大小文件均不把完整字节装进 `Data`；调用方负责在消费完成后原子 `moveItem` 至缓存目录或清理临时文件。
   - `ClosureHTTPTransport` 保持默认回退实现（把测试桩返回的 `Data` 写入 `FileManager.default.temporaryDirectory` 唯一临时文件），既有百余个单测零破坏。
2. **账户隔离的有界 ETag 磁盘缓存（`FileTransferDiskCache`）**：
   - 存放于 `Caches/HappyClaw/<accountHash>/file-cache/`（受系统磁盘空间回收友好管理，且在 `AccountSession.close(.signOut)` 时彻底清空；不写入 iCloud 备份）。
   - 索引记录 `{ cacheKey, localFilename, etag, contentType, sizeBytes, lastAccessAt }`，上限 **256 MB** 且单文件缓存上限 **128 MB**（超限文件直接流式落盘至临时分享路径，用完即清），采用 LRU 淘汰策略；索引元数据与纯淘汰算法放 `HappyClawCore/FileTransferDiskCachePolicy.swift`。
   - 请求 `/api/groups/:jid/files/download/:path`、`/api/groups/:jid/files/preview/:path` 或 `/api/attachments/:ref` 时：
     - 若命中本地磁盘缓存且有 `etag`，附加 `If-None-Match: <etag>`；
     - 服务端返回 `304 Not Modified` 时刷新 `lastAccessAt` 并立即返回本地 `URL`（零字节正文传输）；
     - 服务端返回 `200 OK` 时流式写新临时文件，原子替换缓存条目并保存新 `ETag`。
   - 所有鉴权头（`Authorization: Bearer ...` / `Cookie`）仅走请求头，绝不拼入 URL 查询参数，避免泄漏至日志或分享目标。
3. **聊天视频卡片与本地 URL 复用（借鉴 Alma `ChatVideoCard`）**：
   - 新增 `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/Messages/ChatVideoCard.swift`（挂载在 `MessageFileAttachmentsView` / `ChatMessageRow` 内，作为轻量无状态子视图，下载状态仍观察列表级 `ChatFileAttachmentCoordinator`）。
   - 视觉与交互：
     - 16:9 或按 `width`/`height` 比例自适应的暖纸面容器卡片（最大宽 320 pt，圆角 14 pt），中心 44×44 pt 播放按钮叠层，右下角显示时长与文件大小（`monospacedDigit`）；
     - 若命中本地 `FileTransferDiskCache` URL，后台 `OffMainWork.run` 用 `AVAssetImageGenerator` 提取单帧缩略图（限制 `maximumSize` 避免大图解码）并入有界 `ChatImageMemoryCache`；未缓存时先展示占位骨架或服务端 `thumbUrl`；
     - 点击播放：命中本地缓存 URL 直接以原生全屏/弹窗 `AVPlayerViewController`（iOS）或 `AVPlayerView`（macOS）打开，实现零等待二次播放；未缓存时先流式下载到磁盘缓存（卡片内显示环形字节进度条并支持点击取消），落盘后立即起播。
   - 框架隔离：仅在 `HappyClawFeatures` 引入 `AVKit` / `AVFoundation`（同步更新 `ci/check_architecture_guards.sh` 白名单并在对应 PR 中注明原因），`HappyClawKit` 与 `HappyClawCore` 保持零媒体 UI 框架依赖。

---

### 3.3 模块 C — 增量同步与上下文瘦身（借鉴 Alma `DeltaAccumulator` / `HerdrSnapshotDelta` / `contextimages`）

#### C.1 WS 握手焦点声明、无损续传快照去重与单会话 `GapResync`

1. **握手 `activeChatJid` 与上行控制帧**：
   - `EventTransportConnection`（`Transports.swift`）新增带默认空实现的方法 `func sendText(_ text: String) async throws`（`URLSessionWebSocketTransport` 转发至 `task.send(.string(text))`）。
   - `HappyClawWebSocketClient`（`HappyClawWebSocket.swift`）新增受 actor 保护的 `activeChatJid: String?` 与方法：
     - `setActiveChatJid(_ chatJid: String?) async`：更新握手参数并在连接处于 `.connected` 且服务端支持 `wsActiveChat`（或已建立连接，未知帧服务端静默忽略）时发送 `{ "type": "set_active_chat", "chatJid": "<jid>" }`（防抖 120 ms，过滤重复同值）。
     - `requestStreamSnapshot(chatJid: String) async`：向服务端发送 `{ "type": "request_stream_snapshot", "chatJid": "<jid>" }`，用于切换进入一个 `active_run_snapshot` 标记为运行中但本地尚无流式状态的会话，或单会话流式停滞补偿。
   - `makeWebSocketURL()` 在存在 `activeChatJid` 时追加 `?activeChatJid=<jid>`（与既有 `afterSeq`、`streamId` 并存）。
2. **与服务端无损续传去重协同**：
   - 当客户端以 `?afterSeq=N&streamId=S&activeChatJid=J` 重连且服务端返回 `ws_resume_ack { gap: false }` 时，服务端不再重复推送全量 `stream_snapshot`（因为丢失的流式增量已在重放帧里或尚未产生变化）。
   - 客户端 `SyncCoordinator` 收到 `.socketResumed(gap: false)` 后保持零全量 REST 拉取；仅当检查到 `active_run_snapshot` 中当前可见会话的 `runId` 在本地 `LiveTurnCell` 缺失或 `runId` 变化且宽限期（800 ms）内未收到任何 `stream_event` / `stream_snapshot` 时，才定向发送一次 `request_stream_snapshot(chatJid)`。
   - 当 `ws_resume_ack { gap: true }` 或冷连时，服务端优先推送 `activeChatJid` 的 `stream_snapshot`（其它后台活跃会话仅经 `active_run_snapshot` 告知运行态，切换过去时再按需 `request_stream_snapshot`），显著降低重连首包带宽与解析抖动。
3. **单会话 `GapResync` 退避器（`Packages/HappyClawCore/Sources/HappyClawCore/GapResyncPolicy.swift`）**：
   - 借鉴 Alma `GapResync` 机制，在 `HappyClawCore` 定义纯状态机 `HCGapResyncBackoff`：
     - 退避序列：`3s → 6s → 12s → 24s → 48s → 60s`（上限 60 s，±20% 确定性/可注入抖动，杜绝多客户端齐步惊群）；
     - 任一会话成功收到有效 `stream_event`、`stream_snapshot` 或 `fetchMessagesAfter` 对账完成后，立即归零该会话退避计数。
   - 触发场景与处置（归口 `SyncCoordinator`，不散落到 View）：
     1. **单会话流式静默/缺失**：`active_run_snapshot` 报告运行中，但 `LiveTurnCell` 无对应 `runId` 或超过 12 s 无任何流式事件且未处于 `usageLimitWait` → 优先发 `request_stream_snapshot(chatJid)`；若服务端不支持（旧版无响应）则降级调一次单会话 `fetchMessagesAfter(afterSequence:)` 核对是否已静默结束。
     2. **增量缺口升级**：单会话检测到 `ingest_sequence` 断裂或 `EventRouter` 局部补偿失败 → 按 `HCGapResyncBackoff` 调度重试，避免弱网下 30 s 看门狗无退避风暴。

#### C.2 Phase 3 协议演进：会话列表与运行态 `HerdrSnapshotDelta` 增量补丁

面向多工作区、多会话高频状态变化，在 `HappyClawKit` + `HappyClawCore` 预埋可协商的增量状态协议（门控：`ServerCapability.sessionDelta`）：

- **线缆协议（WS 帧 `type: "session_delta"` 或 HTTP `GET /api/sessions/delta?sinceVersion=V`）**：
  ```json
  {
    "type": "session_delta",
    "version": 42,
    "baseVersion": 41,
    "set": {
      "runtimeStateByKey": { "web:main#agent:s1": "running" },
      "unreadCountByKey": { "web:main#agent:s1": 2 }
    },
    "unset": ["usageLimitWaitByKey.web:main#agent:s2"],
    "lists": {
      "sessions": {
        "upsert": [{ "id": "s1", "workspaceJid": "web:main", "lastActivity": "2026-12-26T10:00:00Z", "name": "Fix CI" }],
        "remove": ["web:main#agent:s9"],
        "order": ["web:main#agent:s1", "web:main#agent:s3"]
      }
    }
  }
  ```
- **纯函数归并器（`Packages/HappyClawCore/Sources/HappyClawCore/SessionDeltaReducer.swift`）**：
  - 严格版本连续性校验：
    - `delta.version <= state.version` → `.ignoredDuplicate`（幂等丢弃）；
    - `delta.baseVersion != state.version` → `.versionGap(expected: state.version, got: delta.baseVersion)`，由 `SyncCoordinator` 退避触发一次全量列表拉取并重置 `version`；
    - `delta.baseVersion == state.version` → O(变更条目数) 应用 `set` / `unset` / `lists.upsert` / `lists.remove` / `lists.order`，再推进 `state.version = delta.version`。
  - 落库路径仍经单写者 `EventRouter` 提交至 `LocalStore`（主线程 0 次 SQLite 写），随后由 `LocalStoreReader.AsyncValueObservation` 增量驱动侧栏 `SessionFeedModel`。

#### C.3 上下文图片可见性与选择性排除（借鉴 Alma `contextimages`）

1. **模型扩展（`Packages/HappyClawKit/Sources/HappyClawKit/Models.swift`）**：
   - 新增 `ContextImageEntry`（`Codable, Sendable, Equatable, Identifiable`）：
     `id: String`、`messageId: String`、`attachmentIndex: Int`、`mimeType: String?`、`bytes: Int?`、`estimatedTokens: Int?`、`excluded: Bool`、`thumbUrl: String?`、`createdAt: String?`。
   - `ContextUsage` 新增可选字段：`images: [ContextImageEntry]?`、`imageTokens: Int?`（旧服务端缺失时为 `nil`，完全兼容）。
2. **服务端契约（门控：`ServerCapability.contextImages`）**：
   - 读取：复用 `GET /api/groups/:jid/context-usage` 与 WS `context_usage` 帧返回 `images` / `imageTokens`。
   - 切换排除状态：`PATCH /api/groups/:jid/context-images`（查询参数 `agentId=<sessionId>`，请求体 `{ "imageIds": ["..."], "excluded": true|false }`），返回更新后的 `ContextUsage`；下一轮模型调用时服务端跳过 `excluded == true` 的历史图片块（保留文字占位说明），立即释放大量上下文 token。
3. **多端 UI 展示（`SessionInspectorView` 与聊天上下文弹窗）**：
   - 新增独立叶子视图 `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Chat/ContextImagesSection.swift`，挂载于 `SessionInspectorView` 的「上下文窗口」分区及聊天顶部上下文用量弹窗内：
     - 当 `usage.images` 为空或为 `nil` 时不渲染，保持界面干净；
     - 展示图片总张数与估算 token 占比（如 `3 张图片 · 约 4,800 tokens`）；
     - 水平滚动或紧凑列表显示每张图的缩略图（走 `ChatImageMemoryCache` 下采样，绝不主线程 `UIImage(data:)`）、估算 token 与「排除 / 恢复」开关（命中区 `≥ 44×44 pt`，`HCHaptics.selection()`）；
     - 仅当服务端声明 `contextImages` 能力时启用交互开关，否则只读展示图片 token 占用并提示服务端需升级以支持排除；操作采用乐观更新 + 失败回滚与 Toast 提示。

---

## 4. 替代方案与权衡

| 备选方案 | 结论 | 权衡与拒绝理由 |
| --- | --- | --- |
| 模块 A：将 Workflow 折叠进普通 `StreamingStep(.task)` 字段而不单独建 `workflowRuns` | **拒绝** | `StreamingStep` 是扁平步骤结构，强行塞入多阶段 `phases[]` × 多并发 `agents[]` 会破坏与 `shared/stream-steps.ts` 的 1:1 对齐，且落盘 `ChatMessage.workflowRuns` 已有独立模型，分开建模可让流式与历史共用同一 `WorkflowTaskItemMapper` 并做到 `Equatable` 零闪烁交接。 |
| 模块 B：保留 `multipart/form-data` 只加流式 `InputStream` 分界，不切二进制分片协议 | **拒绝** | multipart 无法原生支持任意 offset 断点续传与 `409 { size }` 续传校验，也无法按 `sha256[:16]` 内容寻址秒传去重；采用 `application/octet-stream` 直传 + 分片续传协议更简洁、内存恒定且与 Web/移动端统一。 |
| 模块 B：客户端用 `URLSessionBackgroundConfiguration` 做所有聊天上传 | **暂缓** | 后台会话会引入系统自由调度延迟，导致用户点发送后在前景等待数秒才起传；前景发送优先用 `URLSession` 标准流式分片（配合 `beginBackgroundTask` 保护退后台收尾），仅在未来大视频异步后台任务确有需求时再增配后台会话。 |
| 模块 B：直接将远程 URL 传入 `AVPlayer(url:)` 边下边播 | **拒绝** | HappyClaw 鉴权走 `Authorization: Bearer` / `Cookie`，`AVURLAsset` 自定义请求头在部分 iOS 版本/代理环境下易触发 range 鉴权失败，且二次播放会重复消耗公网流量；采用流式落盘 + `ETag` 本地缓存 URL 后交由 `AVPlayer` 播放，既免去鉴权头兼容坑又能秒开复用。 |
| 模块 C：客户端直接关闭对 `stream_snapshot` 的处理，全部依赖 `afterSeq` 重放 | **拒绝** | 服务端内存重放缓冲有容量上限且重启清零（`gap: true` 时无法重放），新打开会话或跨设备切入也必须依赖 `stream_snapshot` 恢复进行中的卡片；因此采用「`gap: false` 跳过重复推送 + 缺态按需 `request_stream_snapshot`」双保险。 |
| 模块 C：把 `SessionDeltaReducer` 做成全通用 JSON Patch（RFC 6902） | **拒绝** | 通用 JSON Patch 难以在强类型 Swift / GRDB 表结构上保证编译期类型安全与单写者事务效率；采用领域化的 `HerdrSnapshotDelta` 结构（`version` / `baseVersion` / `set` / `unset` / `lists.{upsert,remove,order}`）实现更简单、可单测穷举且防脏写。 |

---

## 5. 向后兼容、隐私安全与回滚

- **持久化（`UserDefaults` / `HCStateCache` / `LocalStore` / iCloud KVS / Keychain）向后兼容性**：
  - `WorkflowRunSnapshot`、`WorkflowAgentSnapshot`、`MessageAttachment`、`ContextUsage`、`StreamSnapshotPayload` 新增字段全部为可选且使用容错解码（`try? decodeIfPresent`），旧版 `LocalStore` SQLite 行、历史 `HCStateCache` 文件与旧版服务端响应均可无损读取。
  - `FileTransferDiskCache` 仅存于 `Caches/HappyClaw/<accountHash>/file-cache/`，不属于权威持久化数据，可随时清空重建；暂存待发附件存放于账号隔离目录并在发送确认或登出时清理，不向 iCloud KVS 写入任何二进制数据。
  - 不变更 `KeychainStore` 与 `AppLockKeychainStore` 存储格式，不新增任何 `NSUbiquitousKeyValueStore` 键。
- **TCC 隐私键与凭据脱敏影响**：
  - 不新增新的 TCC 权限框架调用（既有 `PhotosPicker`、`AVCaptureDevice` 等隐私键已由 `ci/check_engineering_guards.sh` 与 `ci/check_crash_guards.sh` 守卫验证）。
  - 所有上传/下载/视频缓存与控制帧均不把会话 Token、Cookie 拼入 URL 或写入诊断日志；`HCDiagnosticSink` 记录传输事件时仅记录 `uploadId`、分片序号、字节数与状态码，严禁记录文件名中的敏感路径前缀或文件内容。
  - 账号退出（`AccountSession.close(.signOut)`）强制清除当前账号的 `FileTransferDiskCache`、暂存上传目录及内存中的在途上传任务，防止跨账号文件残留；`DemoHub`（`persistsState == false`）所有新端点均返回内存模拟结果，不写磁盘。
- **失败降级与回滚路径**：
  - **服务端版本降级**：所有新端点受 `ServerCapabilities` + `404/405/501` TTL 负缓存双重保护：
    - 无 `binary_attachments`：聊天图片自动回退既有 `OutgoingImageAttachment` Base64 发送；
    - 无 `chunked_upload`：工作区文件上传回退既有 `uploadWorkspaceFile` multipart 路径（沿用 50 MB 提示）；
    - 无 `ws_active_chat`：WS URL 仍可携带或省略 `activeChatJid`，旧服务端忽略未知 query 参数与未知上行 JSON 帧，重连行为与现网一致；
    - 无 `session_delta`：维持既有全量/分页 REST 拉取；
    - 无 `context_images`：隐藏排除按钮，仅展示既有总 token 进度条。
  - **客户端灰度与一键回滚**：
    - 各模块按独立 PR 分批合入，并遵循既有可回滚模式：文件分片上传引擎与 `activeChatJid` 协议各自配内部开关（默认随能力开启），若 TestFlight 出现异常可在不改协议的前提下单 PR 切回旧路径。
    - `AppStore` 零新增代码，回滚任一模块只需还原对应新文件与接线点，不牵连既有状态机。

---

## 6. 拆分与验证计划

### 6.1 拆分 PR 顺序（小步、独立可审、严守 `ci/architecture-baseline.txt`）

| 序号 | PR 主题 | 涉及包 / 关键文件（新增优先，不拉长基线文件） | 前置依赖 | 架构守卫要点 |
| --- | --- | --- | --- | --- |
| **PR-1** | **模块 A（协议与归并）**：`WorkflowStreamingModels` + `StreamEventPayload`/`StreamSnapshotPayload` 扩展 + `StreamTurnReducer` 实时归并 + 契约样例 | `HappyClawKit`（新 `WorkflowStreamingModels.swift`、`StreamSteps.swift`、`StreamTurnReducer.swift`、`HappyClawWebSocket+Frames.swift`、`PasskeyAndPush.swift`、`Models.swift`）、`HappyClawDemo` | 无（服务端已就绪） | `HappyClawKit` 无 SwiftUI；单文件 ≤ 800 行；无 `Dictionary(uniqueKeysWithValues:)` |
| **PR-2** | **模块 A（UI 实时渲染）**：`WorkflowTaskItemMapper` + `LiveTurnCell.workflowRuns` + `StreamingWorkflowRunsView`（`Equatable` 叶子）+ `StreamingTurnRow` 接入 | `HappyClawCore`（新 `WorkflowTaskItemMapper.swift`）、`HappyClawFeatures`（新 `StreamingWorkflowRunsView.swift`、`ChatLiveTurnObserver.swift`、`StreamingTurnRow.swift`、`TurnTraceDisclosures.swift`） | PR-1 | 零新增 `#if os(`；全用 `.hcFont`/`HCHaptics`/`HCMotion.resolve`；命中区 ≥ 44 pt |
| **PR-3** | **模块 B（二进制直传与分片续传协议层）**：`ServerCapability` 扩展 + `AttachmentTransferModels` + `AttachmentTransferAPI`（`/upload`、`/chunk`、`409` offset 续传、`/chunk/finish`）+ `MessageAttachment` 轻量 `ref` 兼容 + 自动降级 | `HappyClawKit`（新 `AttachmentTransferModels.swift`、`AttachmentTransferAPI.swift`、`ServerCapabilities.swift`、`MessageAttachment.swift`）、`HappyClawCore`（新 `FileTransferPolicy.swift`）、`HappyClawDemo` | 服务端附件路由契约冻结 | 禁止 `withTaskGroup` 返回元组（防 Swift 6.3-6.4 `-O` LLVM DSE bug）；`HappyClawAPIClient.swift` 不增行 |
| **PR-4** | **模块 B（分片上传接入 + 流式下载 + ETag 缓存 + `ChatVideoCard`）**：`HTTPTransport.download` + `FileTransferDiskCache` + `AccountSession` 挂 `FileTransferCoordinator` + 聊天/工作区上传接入 + `ChatVideoCard`（AVKit） | `HappyClawKit`（`Transports.swift`、`ReviewAPI.swift`）、`HappyClawCore`（新 `FileTransferDiskCachePolicy.swift`）、`HappyClawFeatures`（新 `FileTransferCoordinator.swift`、`ChatVideoCard.swift`、`ChatFileAttachmentCoordinator.swift`、`WorkspaceFilesBrowserSheet.swift`） | PR-3 | `AppStore` 零新增成员；Views 不直接调 `apiClient`；若引入 `AVKit`/`AVFoundation` 同步更新 `check_architecture_guards.sh` 白名单 |
| **PR-5** | **模块 C（WS 焦点与无损去重 + 单会话 `GapResync`）**：`EventTransportConnection.sendText` + `activeChatJid` / `set_active_chat` / `request_stream_snapshot` + `HCGapResyncBackoff` + `SyncCoordinator` 调度 | `HappyClawKit`（`Transports.swift`、`HappyClawWebSocket.swift`）、`HappyClawCore`（新 `GapResyncPolicy.swift`）、`HappyClawSession`（`SyncCoordinator.swift`、`EventRouter.swift`）、`HappyClawFeatures`、`HappyClawDemo` | 服务端 `ws_resume_ack` 去重分支 | 同步逻辑只进 `SyncCoordinator`；`HappyClawSession` 无 UI 框架与 `#if os(` |
| **PR-6** | **模块 C（Phase 3 `SessionDeltaReducer` + `ContextImagesSection`）**：`SessionDelta` 线缆与纯归并器 + `ContextUsage.images` + `ContextImagesSection`（能力门控） | `HappyClawKit`（新 `SessionDeltaModels.swift`、`Models.swift`）、`HappyClawCore`（新 `SessionDeltaReducer.swift`）、`HappyClawSession`、`HappyClawFeatures`（新 `ContextImagesSection.swift`、`SessionInspectorView.swift`） | PR-5（`ContextImagesSection` 可独立拆分） | `AppStore` 零新增；离线/旧服务端静默隐藏排除开关 |

### 6.2 单元测试与静态守卫（每个 PR 必跑）

1. **三套仓库静态守卫全绿**：
   ```bash
   bash ci/check_engineering_guards.sh
   bash ci/check_crash_guards.sh
   bash ci/check_architecture_guards.sh
   ```
   重点核验：
   - `ci/check_engineering_guards.sh`：零 `Dictionary(uniqueKeysWithValues:)`、零 `try!`/`as!`/`fatalError`、零 `withTaskGroup` 元组返回（保护 Release `-O`）、所有动画经 `HCMotion.resolve`、触觉经 `HCHaptics`、字体经 `.hcFont`/`.hcScaledFont`、测试 `UserDefaults` 仅经 `TestDefaults.suite(named:)`。
   - `ci/check_architecture_guards.sh`：`ci/architecture-baseline.txt` 中 `appstore_lines`、`if_os`、单文件 800 行上限与 `view_api_client` 只降不升。
   - `ci/check_crash_guards.sh`：TCC 隐私键、`Info.plist` XML、零无作用域 `repeatForever` 动画。
2. **Debug 与 Release (`-O`) 全量 SwiftPM 单测**：
   - 运行 `bash ci/run_all_tests.sh`（覆盖全部 8 个 Package）并额外执行 Release 优化编译测试：
     ```bash
     for pkg in HappyClawKit HappyClawDiagnostics HappyClawCore HappyClawDemo HappyClawSession HappyClawVoice HappyClawDesignSystem HappyClawFeatures; do
       swift test -c release --package-path "Packages/$pkg"
     done
     ```
   - 各模块新增核心单测用例（全使用 `ClosureHTTPTransport` / `ClosureEventTransport` / 内存 `LocalStore` / `TestDefaults.suite(named:)`，零真实外网与零 sleep 依赖）：
     - **模块 A**：`WorkflowStreamingTests`（`task_start`/`task_progress`/`task_updated`/`task_notification` 增量合并、空数组不覆盖已有 `phases`/`agents`、`stream_snapshot.taskStates` 恢复、`freezeForInterrupt` 收敛、坏 JSON 字段容错、StreamingObservationBudget 100 次 `text_delta` 对 `StreamingWorkflowRunsView` 零失效）。
     - **模块 B**：`AttachmentTransferTests`（`≤ 8 MB` 直传、`> 8 MB` `FileHandle` 分片、第 2 片返回 `409 { size }` 精确 seek 续传、单分片网络超时退避重试、取消中止、旧服务端 404 降级回 Base64/multipart 负缓存 TTL、流式下载 ETag `200` → `304` 缓存命中、LRU 淘汰与登出清理、峰值内存断言）。
     - **模块 C**：`WSActiveChatAndGapResyncTests`（`makeWebSocketURL` 携带 `activeChatJid`、`set_active_chat` 防抖、`gap: false` 无重复快照拉取、流式静默触发 `request_stream_snapshot` 与 `3s → 60s` 退避归零）、`SessionDeltaReducerTests`（顺序应用、重复版本幂等、版本断裂触发 gap 降级）、`ContextImagesTests`（解码兼容、乐观排除与失败回滚）。
3. **Opus 独立评审门禁**：每个实现 PR 合入前按 `CLAUDE.md` 执行本地 Opus 子代理评审（得分 `≥ 90` 且 `0 blockers`）并生成 `python3 ci/opus_review_gate.py stamp` 指纹。

### 6.3 iOS 27 模拟器 / 真机 / macOS 验证证据

每个涉及 UI 或端到端传输的 PR 合并前须附可复现验证记录：

1. **iOS 27 模拟器（iPhone + iPad / iPhone Duo 尺寸类）**：
   - **模块 A**：Loopback / Demo 模拟多阶段多子代理 Workflow 流式推送，录屏/截图确认实时阶段推进、展开/收起状态在 `UICollectionView` 滚出再滚入以及流式转落盘瞬间无闪烁跳动；亮/暗色、AX5 字号与 `performAccessibilityAudit(for: .hitRegion)` 全绿；
   - **模块 B**：多选 10 张高分辨率照片发送（确认走 `/api/attachments/upload` + 轻量 `ref`，无内存尖峰）；导入 > 20 MB 视频文件上传，中途断网触发 `409` 断点续传并验证进度条与最终文件一致性；点击聊天视频卡片验证首次流式下载与二次 `304`/本地 URL 秒开播放；
   - **模块 C**：前后台切回确认 `gap: false` 下零重复 `stream_snapshot` 与零视口跳动；打开 `SessionInspectorView` 与上下文弹窗核对图片列表与排除/恢复交互。
2. **真机验证（iPhone 120Hz ProMotion）**：
   - Release `-O` 构建在活跃 Workflow 流式输出期间连续上下滚动，确认无掉帧（Hitch Time Ratio `< 5 ms/s`）与 0 次主线程 hang；
   - Wi-Fi ⇄ 蜂窝切换期间的大文件分片上传断点续传与下载落盘内存峰值监控（Instruments Allocations / Xcode Memory Gauge 截图，峰值保持低水位）。
3. **macOS 验证（`HappyClawMac`）**：
   - `xcodegen generate --spec project.yml` 后完成 macOS Debug/Release 编译；
   - 验证 `MacTelegramShellView` 中 Workflow 实时卡片排版、拖拽大文件触发分片上传、原生视频预览播放及 `SessionInspectorView` 上下文图片区域均正常工作且无 `#if os(` 回归。
