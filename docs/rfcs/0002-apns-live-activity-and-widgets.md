# RFC-0002: APNs 生产级加固、推送驱动 Fleet 灵动岛与原生小组件家族接入

- **状态**：Implemented（`#337` 已合入；Codex `gpt-6.3-astra` `high` 对抗终审 **95 / 100，0 Blockers**）
- **关联 RFC**：[RFC-0001](0001-architecture-reset.md)（含 [修订 1](0001-amendment-1.md) / [修订 2](0001-amendment-2.md)，架构边界与 `AppStore` 冻结）、[RFC-0003](0003-ios-fluidity-and-hig-polish.md)（渲染预算与 120Hz 约束）；承接 `#112`
- **覆盖仓库**：`happyclaw`（服务端，当前 Schema v97）、`happyclaw-apple`（iOS / iPadOS / macOS / Widget Extension）
- **日期**：2026-12-28

---

## 1. 现状体检与目标 / 非目标

### 1.1 现状体检（基于双端实测源码）

| 领域 | 当前真实状态（代码证据） | 生产缺口与风险 |
| --- | --- | --- |
| **服务端 APNs 传输（`happyclaw`）** | `src/apns-push.ts` 每次 `sendApnsDirect` 均新建 `http2.connect` + TLS 握手（经代理时每次重做 HTTP `CONNECT`），发完即 `client.close()`；仅支持 `apns-push-type: alert` 与固定 `apns-priority: 10`；`buildApnsBody` 仅输出 `aps.alert`/`aps.sound`/`aps.thread-id`；`markApnsPushSuccess()` 同时改写 `updated_at`；Relay（L565–574）按响应文本子串 `BadDeviceToken` 删令牌；`src/routes/push.ts:291–297` 注销仅按 `device_token + user.id`；`src/web-push.ts` 仅支持 `reply`/`error`/`test`；`src/routes/work-items.ts:192–209` 无乐观版本校验；当前 `src/schema-version.ts` 已为 **v97** | 1) 频繁建断短连接易触发限流；2) 缺失 `apns-collapse-id`/`apns-expiration`/`aps.interruption-level`/`aps.category`/`aps.badge` 与 `background` 静默唤醒；3) 缺不可复用注册身份保护，存在延迟 410 / 旧 session 异步注销误删新绑定的竞态；4) 审批（`WorkStage = 'approval'`）未打通带版本防护的专用 `WORK_ITEM_APPROVAL` 动作端点；5) 无 Live Activity 令牌表、持久化状态机与推送通道 |
| **Apple 端 APNs 注册（`happyclaw-apple`）** | `Apps/iOS/Sources/HappyClawApp.swift` 实现了 iOS 远程通知代理；`Apps/macOS/Sources/HappyClawMacApp.swift` 无 `NSApplicationDelegateAdaptor`，`APNsPushCenter.swift` 的 `requestAuthorizationAndRegister()` 仅覆盖 `#if canImport(UIKit)`；`Apps/iOS/Info.plist` 缺失 `UIBackgroundModes: remote-notification`、`NSSupportsLiveActivities`、`NSSupportsLiveActivitiesFrequentUpdates`；普通注册经 `AppStore.syncAPNsTokenToServer → HappyClawAPIClient.registerAPNsDeviceToken` 且不带设备绑定/隐私策略 | 1) macOS 端无法收 APNs；2) iOS 无法接收静默后台刷新；3) 缺 Live Activities 声明与双令牌通道；4) 普通推送与 Live Activity 的设备级隐私策略无法统一同步 |
| **Fleet 灵动岛** | 提交 `3cb91d9`（#117）移除旧版后，`ci/test_project_capabilities.rb`（L62/L117）与 `ci/audit_regression_test.rb`（L147–148、L280）仍保留禁止 `ActivityAttributes`/`LiveActivityCoordinator`/`NSSupportsLiveActivities`/`FleetDesignTokens.swift` 的硬断言 | 长任务切后台或锁屏后无法在灵动岛 / 锁屏实时查看运行中会话、Workflow 阶段进度、后台 Worker 与待人工确认事项 |
| **原生小组件家族（`Apps/Widgets`）** | 仅有一个 `StaticConfiguration` 的 `HappyClawStatusWidget`（不支持 `.systemLarge`、不可配置、无 Smart Stack `TimelineEntryRelevance`、固定 `.after(900s)` 轮询）；`SystemIntegrationCoordinator.systemSnapshot(for:)` 返回 `updatedAt: .distantPast`（被 `HappyClawRootView.swift` 的 `.task(id:)` 用作稳定比较键）；无活跃任务小组件与 `ControlWidget`；`ci/check_architecture_guards.sh`（L703）未向 `Widgets` 放行 `ActivityKit` / `AppIntents` | 小组件信息密度低、离线不能自然退让、无法直达活跃 Workflow 或通过控制中心一键发起新对话/语音提问 |
| **构建与 TestFlight 发布签名** | `.github/workflows/release.yml` 与 `.github/workflows/ios-ci.yml` 默认关闭 `ENABLE_SYSTEM_EXTENSIONS`，TestFlight 包默认不含 `HappyClawWidgets.appex` 与 `HappyClawShare.appex`；`ci/ensure_apple_capabilities.rb` 无扩展非严格降级；`release.yml` 存在冗余重复 `ruby ci/generate_project.rb`；`mac-testflight` 未接入独立 macOS APNs 能力链路 | 代码合入 `main` 后默认发版仍无扩展；扩展启用、签名验证与安全回滚缺少端到端闭环 |

### 1.2 目标

1. **Direct `.p8` HTTP/2 一等通道**：升级为生产级连接池（完整身份分池、双界并发流、真实 4:2:1:1 加权 DRR 队列、三层解耦重试、单飞建连、`GOAWAY`/`REFUSED_STREAM`/代际 ping、跨重启有界租约 JWT 轮换、不可复用 UUID `registration_id` 全链路防 ABA 清理），补齐常规通知最佳实践头、独立 V2 审批 category（`HC_WORK_ITEM_APPROVAL_V2`）与专用强制版本审批端点、以及按设备限频静默刷新。
2. **推送驱动的统一 Fleet 灵动岛**：服务端升级至 SQLite **v98**（独立安装身份表 `apns_device_installations` 永久保全 `device_secret_hash` 与 `max_binding_epoch`、设备策略表、令牌表与独立高水位表 `apns_live_activity_token_watermarks`、持久化设备状态机、终态墓碑表与事务内持久化投递表 `apns_live_activity_outbox` + `work_items.version`），以显式单调 `binding_epoch` 绑定、完整可执行 SQL 模板 A/B1/B2/C 与状态×事件决策矩阵、带采样边界的 `/reconcile`、以及独立绕开通用广播缓冲的设备定向 WS 发送实现端到端一致性；Apple 端将共享扩展源码隔离至 `Apps/iOS/Shared/`，通过 `EventTransport.connect(request:)` 装饰器与严格按 ID 解析的 `HCActivityKitExecutor` 实现安全协同。
3. **原生小组件家族彻底接入**：拆分 `HCSystemSnapshotContent` 与 `HCSystemSnapshot` v2（保留 `read() throws` + `readForDisplay()`，分别记录 Status 与 Activity 真实刷新时间戳）、引入完整三元组 + 实例白名单 + 有效期的 `privacy-gate.json` 门禁（`stat` 实时感知 + 视图渲染期复核 + 写失败 `unlink` 兜底）与带 `bindingTag` 的工作区实体键，重构 `HappyClawStatusWidget`（非可选 `.all` 默认实体），新增 `HappyClawActivityWidget` 与 3 个 `ControlWidget`（轻量共享 Intent 置于 `Apps/iOS/Shared/HappyClawControlIntents.swift`），补齐 macOS 独立 `HAPPYCLAW_MAC_APNS` 能力链路。
4. **严格无环四段式落地与可验证可回滚的 TestFlight 发布**：以 **Stage 0 → Stage 1A → Stage 1B → Stage 2** 消除编译环、跨文件访问控制错误、文件重叠与行超限风险，统一 5 维发布能力指纹（含 `icloud_kvs`）、无条件 Post-Export 双向（正向+反向）IPA 与 macOS `.pkg` 解包签名验收，以及可安全二次升级的数据库演进纪律。

### 1.3 非目标

- **不扩展 Relay 通道支持 Live Activity**：Direct `.p8` HTTP/2 为唯一一等通道；既有 `APNS_RELAY_URL` 保持普通 alert 向后兼容（仅收紧其 410 删除条件与发前复核）。
- **不在 `AppStore*.swift` 新增任何成员或行数**：严守 RFC-0001 冻结红线。
- **不向 Live Activity 推送高频 `text_delta` / `thinking_delta`**：仅推送低频结构化状态跃迁与 45 秒合并摘要。
- **不重建 Apple Watch Companion Target**：仅通过 `.supplementalActivityFamilies([.small])` 复用 Watch Smart Stack 投影。
- **不在桌面小组件中放高风险写审批按钮（v1）**：审批仅通过专用强制版本通知动作端点（`POST /api/work-items/:id/notification-action`）或深链进主 App 执行。

---

## 2. 模块 1 — 服务端 APNs 生产级加固与 Live Activity 推送协议（`happyclaw` 仓库）

### 2.1 Direct HTTP/2 持久连接池设计

新增 `src/apns-http2-pool.ts`（由 `src/apns-push.ts` 持有池单例，进程退出与测试均调用 `closeAll()` 释放）：

1. **完整分池键、单飞建连与凭据脱敏**：
   - 池键覆盖全部传输与签名身份：
     ```text
     poolKey = `${origin}|${proxyProto}://${proxyHost}:${proxyPort}|${proxyCredHash}|${teamId}|${keyId}|${keyFingerprint}`
     ```
     其中 `proxyCredHash = sha256(username + "\0" + password).slice(0, 12)`（无代理时为 `direct`），`keyFingerprint = sha256(keyPem).slice(0, 12)`。每个 `poolKey` 维护单一 `connectPromise`（single-flight）；物理连接携带递增 `sessionGeneration`，旧连接回调仅当池槽仍指向同一 `sessionGeneration` 时才摘除槽位。
   - **代理安全与错误收敛**：保留现有 `NO_PROXY` 规则；配置了 `HTTPS_PROXY` 但 URL 解析失败或 `CONNECT` 拒绝时，**绝不静默降级直连**，返回 `proxy_config_invalid` / `proxy_connect_rejected(statusCode)`；内层 TLS 显式校验 `alpnProtocol === 'h2'`。所有代理 URL、Basic 凭据、JWT、`.p8`、`CONNECT` 头严禁写入日志与异常（收敛现有 `src/apns-push.ts:378`）。
2. **双界并发流控制与完整定义 DRR 4 级调度器**：
   - 本地配置硬上限 `configuredLocalLimit = 100`；有效并发上限：
     ```typescript
     const remoteMax = remoteSettings.maxConcurrentStreams ?? configuredLocalLimit;
     const baseLimit = Math.min(configuredLocalLimit, Math.max(0, remoteMax));
     const effectiveLimit = !hasCompletedFirstAuth ? Math.min(1, baseLimit) : baseLimit;
     ```
     监听 `remoteSettings` 动态更新并发窗口；全池维持统一在途总上限（**同时计入 `GOAWAY` 排空中的旧连接流与新连接流**）。
   - 总容积上限：`totalInFlight(含 draining) + queued + backoffWaiting <= 512`。队列分 4 级：`P0`（`approval` 通知 / `liveactivity end`）、`P1`（`liveactivity start` / `needsYou` 跃迁）、`P2`（普通 `alert`）、`P3`（常规节流 `liveactivity update` / `background`，同 `(device_id, activity_id)` 合并覆盖最新版）；紧急配额 `reserve = Math.max(16, Math.floor(maxQueue * 0.2))` 专留给 `P0`/`P1`。
   - **完整定义 DRR 调度算法（真实 4:2:1:1 配额，无重复加量子）**：
     ```text
     quantum = { P0: 4, P1: 2, P2: 1, P3: 1 }, deficit = { P0: 0, P1: 0, P2: 0, P3: 0 }
     cursor = 0, needCredit = true   // 保存当前轮询指针与是否需为当前队补量子
     1. 每次调度前扫描 P2/P3 队头：等待时长 >= 2000ms 的条目迁入 P1 队尾；
     2. 当 availableSlots > 0 且存在非空队列时循环：
        q = ORDER[cursor]  // [P0, P1, P2, P3]
        if queue[q].isEmpty:
            deficit[q] = 0; cursor = (cursor + 1) % 4; needCredit = true; continue
        if needCredit:
            deficit[q] = min(deficit[q] + quantum[q], 2 * quantum[q]); needCredit = false
        while deficit[q] >= 1 && availableSlots > 0 && !queue[q].isEmpty:
            dispatch(queue[q].pop()); deficit[q] -= 1
        if queue[q].isEmpty:
            deficit[q] = 0; cursor = (cursor + 1) % 4; needCredit = true
        else if deficit[q] < 1:
            cursor = (cursor + 1) % 4; needCredit = true
        else:
            // 流槽耗尽但当前队仍有剩余 deficit：保留 cursor 与 needCredit = false，
            // 下次流槽释放唤醒后直接续耗剩余 deficit，绝不重复叠加 quantum
            break
     ```
     无论 `effectiveLimit == 1` 或 `> 1` 均走同一套 DRR 状态机：禁用 aging 时长期饱和队列严格产生 `4:2:1:1` 出队配额；启用 2000ms aging 时按实际调度队列配额防饥饿，并以单逻辑请求 `10_000 ms` deadline 兜底。
   - **三层解耦重试与超时模型**：
     1. **物理流尝试层**：单次 HTTP/2 stream 清理使用幂等 `releaseAttemptOnce()`，仅对未送出（`stream.pending || stream.id === undefined`、`stream.id > lastStreamID`、`NGHTTP2_REFUSED_STREAM`）透明重试最多 1 次；已写完请求体后断链无响应返回 `{ ok: false, deliveryState: 'unknown', reason: 'transport_closed_after_write' }`，**传输层绝不盲重发**；
     2. **逻辑请求层**：从入队到 `settleRequestOnce()` 总 deadline = `10_000 ms`（退避前先释放流槽位）；
     3. **业务持久终态层**：仅用于 `apns_live_activity_outbox` 中的幂等 `event: "end"`（携带相同终态 `rev`/`eventTs`，由持久化调度器按 `max(backoff(5s/15s/45s), retryAfterMs)` 跨逻辑请求重试最多 3 次，独立于 10s 单次请求 deadline）。
3. **`GOAWAY`、半开探测与真实进程退出清理**：
   - `goaway` 收到后按 `sessionGeneration` 摘除池槽，保留旧连接排空 `stream.id <= lastStreamID` 的响应；stream 级 `frameError` 仅关单流，session 级错误立即销毁 session 与底层 `CONNECT` 隧道 socket；空闲 > 45s 复用前按 `sessionGeneration` 单飞 `session.ping()`（5s 超时仅销毁旧连接）；连续 5 分钟空闲自动 `close()`；进程 `SIGTERM`/`SIGINT`、rollout draining 与测试 teardown 均接入 `closeAll()`。
4. **跨重启严格滚动 20 分钟租约 JWT 轮换与冷却持久化**：
   - 内存缓存 `{ token, issuedAtSec, generation, cacheKey: "${teamId}:${keyId}:${keyFingerprint}" }`，正常 TTL 50 分钟（3000s），进程内硬最小轮换间隔 `1200s`（20 分钟）。
   - **严格滚动窗口签发租约（不落盘明文 JWT，消除固定窗口跨界漏洞）**：在 `router_state` 事务化持久化 `apns_jwt_lease:<teamId>:<keyId>:<keyFingerprint>` = `{ lastIssuedAtSec, nextAllowedIssueAtSec, cooldownUntilSec, lastBootReissueAtSec }`（先落盘再发推）。进程冷启动时：
     - 若 `nowSec < cooldownUntilSec`：严格禁止签发直至冷却结束；
     - 若 `nowSec < nextAllowedIssueAtSec`：仅当 **`lastBootReissueAtSec === null || nowSec - lastBootReissueAtSec >= 1200`** 时才允许 1 次冷启动紧急首签，并在同一事务中写入 `lastBootReissueAtSec = nowSec`、`lastIssuedAtSec = nowSec`、`nextAllowedIssueAtSec = nowSec + 1200`（任意滚动 1200 秒窗口内至多 1 次紧急首签，彻底杜绝 t=1199 / t=1201 连续重启签发；HappyClaw 为单进程 SQLite WAL 架构，多实例水平扩容须前置外置共享签名器）。
   - 墙钟回拨（`nowSec < lastIssuedAtSec`）记高危告警并拒绝高频重签；并发 `403 ExpiredProviderToken` 按 `generation` 判定复用或满 20m 后单飞重签；`429 TooManyProviderTokenUpdates` 按 `cacheKey` 共享冷却至 `max(nowSec + 120, issuedAtSec + 1200)`；其他 `429`/`500`/`503` 严格尊重 `Retry-After`。
5. **不可复用 UUID `registration_id` 全链路保护与独立环境核验的错误隔离**：
   - 两张令牌表统一维护 **UUIDv4 `registration_id TEXT NOT NULL`** 与 `registered_at_ms INTEGER NOT NULL`、`last_success_at_ms INTEGER`（`apns_push_subscriptions` 成功写入时**同时双写 `last_success_at` ISO-8601 与 `last_success_at_ms`**，兼容旧 `/status` 客户端）。
   - **同绑定重复注册幂等保序**：对已存在同 `(device_token, user_id, session_id, binding_id)` 的重复注册确认（如工作区刷新重调 `/register`），**保留原 `registration_id` 与既有 `consecutive_bad_token_count`**，绝不重新签发 UUID 或清空错误计数；仅当 `device_token` 变化、从 legacy 升级或高 epoch 改绑时才生成全新 UUID 并清零错误计数。
   - **发前全维度复核（Direct、Outbox、重试、重连、Relay 均执行）**：每次物理写入前重读 DB 核验 `(user_id, session_id, binding_id, registration_id, privacy_mode, full_preview_lease_until_ms)` 仍有效且匹配当前绑定；不匹配中止发送；若租约已到期（剩余 `< 1s`）或策略为 `redacted` 则即时重编为匿名载荷；若仍为有效明文，强制将本次 `apns-expiration` 截断为 `Math.min(defaultBizExpirationSec, Math.floor(full_preview_lease_until_ms / 1000))`。
   - **旧协议与新绑定记录的严格隔离**：未带 `binding_id` 的旧式 `/register` 仅允许操作 `binding_id IS NULL` 的 legacy 行（若 `device_token` 已归属 `binding_id IS NOT NULL` 的新绑定行，返回 `409 device_token_bound`，绝不覆盖/删行！）；未带 `binding_id`/`registration_id` 的旧式 `/unregister` 强制 `WHERE device_token = ? AND user_id = ? AND session_id = ? AND binding_id IS NULL`；新式 `/unregister` 必须校验 `device_secret` 并约束 `AND binding_id = ? AND registration_id = ?`。Relay 仅在明确 HTTP `410` + 结构化 JSON `reason === 'Unregistered'` 时删表，彻底移除 `text.includes('BadDeviceToken')`。
   - **精准错误分级（独立配置核验 + 请求发起时间 NULL 安全守卫 + 最小样本熔断）**：
     - **确认失效（版本化删除）**：仅 HTTP `410` + 结构化 JSON `reason === 'Unregistered'`（带有效 APNs 毫秒 timestamp 时附加 `AND registered_at_ms <= ?`；将 SQL `changes > 0` 反馈给状态机）；
     - **`BadDeviceToken` 隔离与受保护摘除**：仅严格匹配 HTTP `400` + 结构化 `reason === 'BadDeviceToken'`，且**同时满足**：① 服务端独立显式配置（`APNS_ENV` 与白名单 `APNS_BUNDLE_ID`）与该记录的 `environment`/`bundle_id` 一致；② 批量熔断保护——当过去 5 分钟样本数 `sampleCount >= 10` 且异常率 `badTokenRate > 0.20` 时触发全池熔断暂停自动删表并告警（样本 `< 10` 时不触发误熔断，正常累计受保护单条观测）；③ 迟到失败防覆盖采用 SQL NULL 安全条件 **`WHERE ... AND (last_success_at_ms IS NULL OR last_success_at_ms < :attempt_started_at_ms)`**（既覆盖从未成功的新注册，也防止旧失败覆盖新成功）；④ 同一 `registration_id` 在满足 `last_bad_token_at_ms IS NULL OR attemptStartedAtMs - last_bad_token_at_ms >= 600_000` 条件下累计达 3 次有效观测后才按 `registration_id` 单条摘除；任意 200 成功原子清零错误计数与原因；
     - **`DeviceTokenNotForTopic` 与非常规 `400 + Unregistered`**：永久隔离诊断，绝不自动删表；HTTP `413`/`403`/其他 `400`/`429`/`5xx`/超时绝不删表。

### 2.2 常规推送最佳实践头、独立 V2 审批契约与静默刷新

1. **APNs Header 与 Payload 精确规范**：

| 字段 / Header | 规范取值与边界 |
| --- | --- |
| `apns-id` | 服务端生成 UUIDv4（日志追踪，不作为业务 exactly-once 保证） |
| `apns-topic` | 普通通知 / 静默推送：白名单校验后的主 App `bundle_id`；Live Activity：`<bundle_id>.push-type.liveactivity` |
| `apns-push-type` | `'alert'` \| `'background'` \| `'liveactivity'` |
| `apns-priority` | `'10'`（普通 `alert`、紧急 `liveactivity start` / `needsYou` / `end`）；`'5'`（`background` 强制 5；常规节流 `liveactivity update` 默认 5） |
| `apns-collapse-id` | 严格 ≤ 64 UTF-8 字节 ASCII，含 `account_hash` 前 8 位防跨账号折叠：回复 `r:<acc8>:<sha1-16(chatJid)>`、审批 `a:<acc8>:<sha1-16(workItemId)>`、静默刷新 `w:<acc8>` |
| `apns-expiration` | Unix 秒：`alert` 回复 `now + 86400`、审批/提问 `now + 21600`、`background` `now + 1800`、`liveactivity update` `now + 300`、`liveactivity end` `now + 600`；普通明文通知取 `min(业务过期, floor(full_preview_lease_until_ms / 1000))`；**`liveactivity start` 统一采用唯一公式** `min(nowSec + 600, floor(startExpiresAtMs / 1000), isPlaintext ? floor(fullPreviewLeaseUntilMs / 1000) : +Infinity)`，杜绝授权到期后投递明文或延后重获 600s 窗口 |
| `aps.interruption-level` | 仅当设备策略 `time_sensitive_enabled === true` 且 `kind` 为 `'approval'` / `'question'` 时设为 `'time-sensitive'`；其余一律降级 `'active'`（`background` 省略） |
| `aps.category` | **仅当** `WorkStage === 'approval'`、设备能力 `supports_versioned_work_item_actions === 1` 且发前复核 `privacy_mode === 'full'` 且明文租约有效时，设为全新独立 V2 标识符 **`'HC_WORK_ITEM_APPROVAL_V2'`**（彻底与旧客户端已注册的 `'WORK_ITEM_APPROVAL'` 隔离！），自定义字段必带 `{ accountHash, bindingTag, workItemId, expectedVersion, approvalToken }` |
| `aps.badge` | 仅当设备策略 `badge_enabled === true` 时下发（去噪后可操作待处理数上限 999，归零显式发 `0`）；关闭角标时省略 |
| `aps.content-available` | `background` 推送设为 `1`，严格省略 `alert`/`sound`/`badge`，仅带 `{ hcBackgroundSync: 'widgets', accountHash, syncRev }` |

2. **独立 V2 审批动作与自包含可验证 `approvalToken` 协议**：
   - **独立标识符隔离**：客户端原有 `WORK_ITEM_APPROVAL` / `APPROVE_WORK_ITEM` / `STOP_WORK_ITEM` 沿用于无版本 `/approve`·`/stop`；本 RFC 启用全新独立 V2 标识符：
     - Category：**`HC_WORK_ITEM_APPROVAL_V2`**
     - Actions：**`HC_APPROVE_WORK_ITEM_V2`**、**`HC_STOP_WORK_ITEM_V2`**
     - 新客户端注册 V2 category 且仅绑定至专用强制版本端点 `POST /api/work-items/:id/notification-action`；对历史遗留的旧 `WORK_ITEM_APPROVAL` 动作仅打开详情页、绝不执行静默写入；旧二进制客户端未注册 V2 category，降级后 iOS 不显示快捷操作按钮。
   - **自包含 `approvalToken` 签发与 6 步验证协议**：
     - 在 SQLite **v98** 为 `work_items` 新增 `version INTEGER NOT NULL DEFAULT 1`（`src/work-items.ts`、`src/work-item-store.ts` 同步更新，每次 `updateWorkItem` 原子 `version = version + 1`）；
     - 服务端在 `router_state` 持久化密钥 `apns_approval_hmac_secret` 与单调世代 `apns_approval_hmac_key_gen`（初始 `1`，降级后二次升级轮换密钥并 `keyGen += 1`），签发**自包含**令牌：
       ```text
       claimsB64     = base64url(JSON.stringify({ accountHash, bindingId, deviceId, exp: expiresAtSec, keyGen, userId, v: 2, ver: expectedVersion, workItemId }))
       sigB64        = base64url(HMAC-SHA256(secret, "v2|" + claimsB64))
       approvalToken = claimsB64 + "." + sigB64
       ```
       其中 `exp = min(nowSec + 21600, floor(full_preview_lease_until_ms / 1000))`，客户端原样透传 `approvalToken`，服务端无需查外部签发库即可重建并验证全部上下文。
     - **`POST /api/work-items/:id/notification-action`**（`src/routes/work-items.ts`）强制 Zod 校验 `{ action: 'approve' | 'stop', expected_version: int>=1, device_id: uuid, binding_id: uuid, account_hash: hex16, approval_token: string }`：
       - **事务外前置快拒**：解析两段 base64url claims 结构、校验 `v === 2` 与字段类型；若全局 `APNS_HIDE_PREVIEW === true` 立即拒绝返回 `409 { code: 'approval_privacy_revoked' }`；
       - **单一 `BEGIN IMMEDIATE ... COMMIT` 写事务内原子闭环**（彻底消除 `web-context.ts` 30s 会话缓存与 `rollout.ts` 双进程并发期间改绑/撤销/策略收紧的 TOCTOU 窗口！）：
         1. 重新查询 `user_sessions` 核验当前会话真实存活且未过期；
         2. 核验 `apns_device_installations.current_binding_id === binding_id`；
         3. 核验 `apns_device_policies` 匹配 `(device_id, user_id, session_id, binding_id, account_hash)` 且 `privacy_mode === 'full'`、`full_preview_lease_until_ms > nowMs`、`supports_versioned_work_item_actions === 1` 且全局 `APNS_HIDE_PREVIEW !== true`；
         4. 读取当前 `router_state['apns_approval_hmac_secret']` / `apns_approval_hmac_key_gen`，恒定时间验证 HMAC-SHA256 签名并复核 `claims.keyGen === currentKeyGen`、`nowSec <= claims.exp` 以及 claims 中 `(userId, deviceId, bindingId, accountHash, workItemId, ver)` 与请求及 DB 完全一致；
         5. 在 `src/work-item-service.ts` 同一事务内校验 owner 权限、`stage === 'approval'`（`approve` 时）并执行 `WHERE id = ? AND version = ?` 原子 CAS，不匹配返回 `409 { code: 'work_item_version_conflict' }`；
       - **事务提交后**：**仅当事务成功提交且 `changes === 1` 后**才在事务外触发写权限授予、广播与 Worker 调度副作用。
   - **降级矩阵全闭环**：客户端降级（不识别 V2 category → 无按钮）；服务端降级 v97（`/notification-action` 404 → 新客户端 fail-closed 绝不回退 `/approve`）；双重降级（无按钮）；重升 v98（`work_items.version += 1000` + 密钥轮换 `keyGen += 1` → 历史通知必拒）。既有交互式 UI `/approve`·`/stop` 保持 100% 向后兼容。

| 服务端真实 `WorkStage`（`src/work-items.ts:294–328`，直接复用 `deriveWorkStage`） | Fleet `HCFleetItemKind` | 普通 APNs 推送与动作 |
| --- | --- | --- |
| `approval`（`!writable && !approvedAt && lastReport === 'ready'`） | `.approval`（`needsYou`） | `kind: 'approval'`；仅当 `supports_versioned_work_item_actions === 1` 且 `full` 租约有效时带 `HC_WORK_ITEM_APPROVAL_V2` + `{ accountHash, bindingTag, workItemId, expectedVersion, approvalToken }` |
| `answer` | `.question`（`needsYou`） | `kind: 'question'`；无审批按钮，点击打开详情回答 |
| `blocked`（`lastReport === 'blocked'`） | `.blocked`（`needsYou`，**绝不映射为 `.approval`**） | `kind: 'blocked'`；**无审批按钮**，点击打开详情提供跟进输入 |
| `failed` | `.failed`（`failed`） | `kind: 'error'`（`interruption-level: 'active'`）；点击查看失败详情 |
| `working` | `.working`（`working`, `isBackground: true`） | 仅驱动 Fleet Live Activity |
| `idle` | 不计入活跃 | 不发通知 |
| `ended` | 近 3 分钟 `completed` → `.done`；`failed` → `.failed`；其余忽略 | 按既有终态通知规则 |

3. **静默唤醒（`background`）按设备限频**：按 `(user_id, device_id)` 限制**最小间隔 20 分钟且滚动 1 小时最多 2 次**，仅在目标 `device_id` 无活跃前台在场且发生高价值状态变化时经 10 秒 trailing debounce 触发；强退 App 或低电量模式不保证唤醒。

### 2.3 SQLite 迁移（Schema v97 → v98）、独立安装高水位与二次升级安全

> **基线校验**：当前服务端 `prod` 分支 `src/schema-version.ts` 已为 `CURRENT_SCHEMA_VERSION = 97`（`tests/db-upgrade-safety.test.ts:244–247`、`docs/fork-patches.md:41`）。本次迁移目标为 **`CURRENT_SCHEMA_VERSION = 98`**。

1. **按服务域隔离安装凭证、绑定复用规则与显式 `POST /device-bind`**：
   - 客户端在**本机非同步 Keychain**（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）按已规范化的服务器域键（由 `HappyClawCore` `ServerURLPolicy.normalize` 产出后再传入 `HappyClawKit`）独立存储完整安装与绑定恢复记录 `APNsPersistedBindingRecord`：
     - 安装凭据：`device_id`（随机 UUIDv4）、`device_secret`（32 字节随机数，严格 64 位小写 hex `/^[0-9a-f]{64}$/`，服务端存 SHA-256 哈希并以 `crypto.timingSafeEqual` 校验）、`binding_epoch`（单调正整数）；
     - 当前绑定恢复上下文（按 `(normalizedServerURL, deviceId, bindingId)` 严格隔离）：`userId`、`accountHash`、`binding_id`、`binding_tag`、`server_generation`、`confirmedPolicySummary: ConfirmedDevicePolicy?`（与 `device-bind`/`device-policy` 返回的 9 字段共享 DTO 完全对齐）、`minAllowedPrivacyEpoch`（按当前绑定隔离、新绑定以服务端初始 `1` 初始化，冗余存本机非同步 Keychain 即使 `ENOSPC` `unlink` 重启后仍可恢复）、`start_token_op_seq`、按 `activity_id` 维度的 `token_op_seq`、`reconciliation_gen`，以及按 `(normalizedServerURL, bindingId, token)` 作用域保存的普通 APNs `registration_id`。
   - **明确区分「复用原绑定」与「递增 `binding_epoch` 重绑」（彻底防止冷启动抹掉在途灵动岛与工作区配置）**：

| 场景 | `binding_epoch` 策略 | 服务端行为 |
| --- | --- | --- |
| 同一 `(normalizedServerURL, userId)` 常规冷恢复（Keychain 已有 `binding_id`/`binding_epoch`） | **复用原 `binding_epoch` 与 `binding_id`（严禁递增！）** | 幂等核验 `(user_id, session_id, binding_id, server_generation)` 仍有效则原样返回既有 `binding_id`，**完整保留**全部 LA 状态/令牌/Outbox/策略；若因会话失效、已撤销或服务端降级重升 `server_generation` 变更返回 `409 rebind_required`，再由当前活跃认证世代递增 `binding_epoch += 1` 执行受控重绑 |
| `POST /device-bind` 网络超时后重试 | **复用同一次已落盘的 `binding_epoch`** | 幂等返回已有 `binding_id` |
| 服务端已完成 7 表同事务迁移的改密后会话 | 优先按原 `binding_epoch` 校验复用迁移后的 `binding_id`（失败再受控重绑） | 复用已迁移绑定 |
| 首次建绑 / 交互式重新登录 / 切换账号 | **先持久化自增 `binding_epoch += 1` 后提交** | 原子清旧绑定 7 表并签发新 `binding_id` / `binding_tag` |
| 旧异步任务收到 `409 stale_binding_epoch` / `binding_mismatch` | **严禁自行递增 epoch 抢回设备** | 直接中止旧任务 |

   - **独立安装身份表（永不随会话删除销毁高水位与密钥哈希）**：
     - `apns_device_installations` 独立持久化 `(device_id, device_secret_hash, max_binding_epoch, current_binding_id, start_token_op_seq, start_token_payload_hash, start_token_deleted_at_ms, server_generation, revoked_at_ms)`；
     - `user_sessions` `AFTER DELETE` 触发器只清理当前会话的 7 张会话态表并将 `apns_device_installations.current_binding_id = NULL, revoked_at_ms = ...`，**绝不删除 `apns_device_installations` 行**——因此 `A(epoch=10) → B(epoch=11) → B 登出` 后迟到的 `A(epoch=10)` 必被 `409 stale_binding_epoch` 拒绝。
   - **`POST /api/push/apns/device-bind` 事务铁律（唯一允许建行或跨账号/跨会话改绑的接口）**：
     - 事务内**重新查询 `user_sessions`** 核验调用会话仍真实存活未过期；
     - 若 `apns_device_installations` 已存在该 `device_id`：恒定时间校验 `device_secret_hash`；若 `incoming_epoch < max_binding_epoch`，或 `incoming_epoch == max_binding_epoch` 且（`current_binding_id IS NULL`、或 `server_generation` 不匹配、或归属非同一 `(user_id, session_id)`）→ 若归属当前最新会话需重绑返回 `409 rebind_required`（含 `min_next_epoch = max_binding_epoch + 1`），旧会话/旧 epoch 一律返回 **`409 stale_binding_epoch`**；仅当 `incoming_epoch == max_binding_epoch` 且当前有效绑定属同一 `(user_id, session_id)` 时**幂等复用返回已有 `binding_id`**（不动 7 表与既有 `policy_revision`）；
     - 仅当首次插入或 `incoming_epoch > max_binding_epoch` 时：原子推进 `max_binding_epoch`、签发全新 UUIDv4 **`binding_id`** 与 **`binding_tag = lowercaseHex(SHA256(UTF8(binding_id))[0..<8])`**（原始 8 字节转 16 位小写 hex；向量：`binding_id = "11111111-2222-4333-8444-555555555555" → "cf4c4732fd3b8f8a"`），重置 `start_token_op_seq = 0`、`start_token_payload_hash = NULL`、`start_token_last_registration_id = NULL`、`start_token_deleted_at_ms = NULL`、`revoked_at_ms = NULL`；同步删除该 `device_id` 旧绑定名下 7 张表并令旧 presence/WS 绑定失效；重建 `apns_device_policies` 且重置 `policy_revision = 0`、`binding_token_revision = 0`、`privacy_mode = 'redacted'`。
     - **所有后续新协议设备写/读接口必须携带 `binding_id`** 并校验 `apns_device_installations.current_binding_id = binding_id` 与 `apns_device_policies(device_id, user_id, session_id, binding_id)` 一致（不匹配返回 `409 binding_mismatch`，**严禁**在其他接口隐式改绑）。

2. **Schema v98 DDL（7 张新表 + 两表增量列与双触发器，全部显式 `NOT NULL` 与范围 `CHECK`）**：

```sql
-- 1) 独立设备安装身份与高水位表（不随 user_sessions 删除，永久保全密钥、epoch 与 start 操作摘要）
CREATE TABLE IF NOT EXISTS apns_device_installations (
  device_id TEXT PRIMARY KEY NOT NULL,
  device_secret_hash TEXT NOT NULL,
  max_binding_epoch INTEGER NOT NULL CHECK (max_binding_epoch >= 1),
  current_binding_id TEXT,
  start_token_op_seq INTEGER NOT NULL DEFAULT 0 CHECK (start_token_op_seq >= 0),
  start_token_payload_hash TEXT,
  start_token_last_registration_id TEXT,
  start_token_deleted_at_ms INTEGER,
  server_generation INTEGER NOT NULL DEFAULT 1 CHECK (server_generation >= 1),
  revoked_at_ms INTEGER,
  updated_at_ms INTEGER NOT NULL
);

-- 2) 设备级统一策略表（含绑定级全局 binding_token_revision、privacy_epoch、对账与设备删除幂等落点）
CREATE TABLE IF NOT EXISTS apns_device_policies (
  device_id TEXT PRIMARY KEY NOT NULL,
  user_id TEXT NOT NULL,
  session_id TEXT NOT NULL,
  binding_id TEXT NOT NULL UNIQUE,
  binding_tag TEXT NOT NULL,
  binding_epoch INTEGER NOT NULL CHECK (binding_epoch >= 1),
  account_hash TEXT NOT NULL,
  policy_revision INTEGER NOT NULL DEFAULT 0 CHECK (policy_revision >= 0),
  privacy_epoch INTEGER NOT NULL DEFAULT 1 CHECK (typeof(privacy_epoch) = 'integer' AND privacy_epoch BETWEEN 1 AND 999999999),
  binding_token_revision INTEGER NOT NULL DEFAULT 0 CHECK (binding_token_revision >= 0),
  reconciliation_gen INTEGER NOT NULL DEFAULT 0 CHECK (reconciliation_gen >= 0),
  last_reconcile_payload_hash TEXT,
  last_reconcile_response_json TEXT,
  last_device_delete_op_id TEXT,
  last_device_delete_response_json TEXT,
  privacy_mode TEXT NOT NULL DEFAULT 'redacted' CHECK (privacy_mode IN ('full', 'redacted')),
  full_preview_lease_until_ms INTEGER,
  badge_enabled INTEGER NOT NULL DEFAULT 1 CHECK (badge_enabled IN (0, 1)),
  time_sensitive_enabled INTEGER NOT NULL DEFAULT 0 CHECK (time_sensitive_enabled IN (0, 1)),
  live_activity_enabled INTEGER NOT NULL DEFAULT 1 CHECK (live_activity_enabled IN (0, 1)),
  supports_versioned_work_item_actions INTEGER NOT NULL DEFAULT 0 CHECK (supports_versioned_work_item_actions IN (0, 1)),
  updated_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_apns_device_policies_user ON apns_device_policies(user_id);
CREATE INDEX IF NOT EXISTS idx_apns_device_policies_session ON apns_device_policies(session_id);

-- 3) Live Activity 令牌表（push_to_update 强约束 fleet_instance_id 非空）
CREATE TABLE IF NOT EXISTS apns_live_activity_tokens (
  token TEXT PRIMARY KEY NOT NULL,
  token_kind TEXT NOT NULL CHECK (token_kind IN ('push_to_start', 'push_to_update')),
  user_id TEXT NOT NULL,
  session_id TEXT NOT NULL,
  binding_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  account_hash TEXT NOT NULL,
  activity_id TEXT,
  fleet_instance_id TEXT,
  bundle_id TEXT NOT NULL,
  environment TEXT NOT NULL DEFAULT 'production' CHECK (environment IN ('production', 'sandbox')),
  registration_id TEXT NOT NULL,
  token_op_seq INTEGER NOT NULL DEFAULT 0 CHECK (token_op_seq >= 0),
  registered_at_ms INTEGER NOT NULL,
  last_success_at_ms INTEGER,
  last_error_reason TEXT,
  consecutive_bad_token_count INTEGER NOT NULL DEFAULT 0 CHECK (consecutive_bad_token_count >= 0),
  last_bad_token_at_ms INTEGER,
  CHECK (
    (token_kind = 'push_to_start' AND activity_id IS NULL)
    OR (
      token_kind = 'push_to_update'
      AND activity_id IS NOT NULL AND length(activity_id) > 0
      AND fleet_instance_id IS NOT NULL AND length(fleet_instance_id) > 0
    )
  )
);
CREATE INDEX IF NOT EXISTS idx_apns_la_tokens_user_device
  ON apns_live_activity_tokens(user_id, device_id, token_kind);
CREATE INDEX IF NOT EXISTS idx_apns_la_tokens_session
  ON apns_live_activity_tokens(session_id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_apns_la_tokens_device_start
  ON apns_live_activity_tokens(device_id, token_kind)
  WHERE token_kind = 'push_to_start';
CREATE UNIQUE INDEX IF NOT EXISTS idx_apns_la_tokens_device_activity
  ON apns_live_activity_tokens(device_id, activity_id)
  WHERE token_kind = 'push_to_update';

-- 4) 单活动操作序号独立高水位表（按 (binding_id, activity_id) 隔离，防删行后旧 seq 借 INSERT 复活）
CREATE TABLE IF NOT EXISTS apns_live_activity_token_watermarks (
  binding_id TEXT NOT NULL,
  activity_id TEXT NOT NULL,
  session_id TEXT NOT NULL,
  max_token_op_seq INTEGER NOT NULL CHECK (max_token_op_seq >= 0),
  last_payload_hash TEXT,
  last_registration_id TEXT,
  deleted_at_ms INTEGER,
  updated_at_ms INTEGER NOT NULL,
  PRIMARY KEY (binding_id, activity_id)
);
CREATE INDEX IF NOT EXISTS idx_apns_la_token_watermarks_session
  ON apns_live_activity_token_watermarks(session_id);

-- 5) 持久化设备 Live Activity 状态机（分离超时冷却与本轮重试预算、记录 created_privacy_epoch 与迟到接管凭据）
CREATE TABLE IF NOT EXISTS apns_live_activity_device_state (
  user_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  session_id TEXT NOT NULL,
  binding_id TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('idle', 'start_pending', 'active', 'ending', 'ended')),
  claim_source TEXT CHECK (claim_source IN ('local', 'remote')),
  fleet_instance_id TEXT NOT NULL,
  created_privacy_epoch INTEGER NOT NULL DEFAULT 1 CHECK (typeof(created_privacy_epoch) = 'integer' AND created_privacy_epoch BETWEEN 1 AND 999999999),
  primary_activity_id TEXT,
  instance_started_at_ms INTEGER NOT NULL,
  last_rev INTEGER NOT NULL DEFAULT 0 CHECK (last_rev >= 0),
  last_event_ts INTEGER NOT NULL DEFAULT 0 CHECK (last_event_ts >= 0),
  row_version INTEGER NOT NULL DEFAULT 1 CHECK (row_version >= 1),
  start_attempt_id TEXT,
  start_expires_at_ms INTEGER,
  next_start_allowed_at_ms INTEGER,
  start_retry_count_in_cycle INTEGER NOT NULL DEFAULT 0 CHECK (start_retry_count_in_cycle >= 0),
  last_timed_out_instance_id TEXT,
  last_timed_out_attempt_id TEXT,
  late_accept_until_ms INTEGER,
  pending_end INTEGER NOT NULL DEFAULT 0 CHECK (pending_end IN (0, 1)),
  restart_after_end INTEGER NOT NULL DEFAULT 0 CHECK (restart_after_end IN (0, 1)),
  end_retry_count INTEGER NOT NULL DEFAULT 0 CHECK (end_retry_count >= 0),
  end_unconfirmed_until_ms INTEGER,
  user_dismissed_instance_id TEXT,
  updated_at_ms INTEGER NOT NULL,
  PRIMARY KEY (user_id, device_id)
);
CREATE INDEX IF NOT EXISTS idx_apns_la_device_state_session
  ON apns_live_activity_device_state(session_id);

-- 6) 多实例终态墓碑表（15 分钟 TTL 防复活）
CREATE TABLE IF NOT EXISTS apns_live_activity_tombstones (
  user_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  session_id TEXT NOT NULL,
  fleet_instance_id TEXT NOT NULL,
  ended_at_ms INTEGER NOT NULL,
  expires_at_ms INTEGER NOT NULL,
  PRIMARY KEY (user_id, device_id, fleet_instance_id)
);
CREATE INDEX IF NOT EXISTS idx_apns_la_tombstones_expires
  ON apns_live_activity_tombstones(expires_at_ms);
CREATE INDEX IF NOT EXISTS idx_apns_la_tombstones_session
  ON apns_live_activity_tombstones(session_id);

-- 7) 事务内持久化待投递 Outbox（完整 pending→claimed→sending→accepted/rejected/unknown 状态机）
CREATE TABLE IF NOT EXISTS apns_live_activity_outbox (
  id TEXT PRIMARY KEY NOT NULL,
  user_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  session_id TEXT NOT NULL,
  binding_id TEXT NOT NULL,
  fleet_instance_id TEXT NOT NULL,
  start_attempt_id TEXT,
  event_kind TEXT NOT NULL CHECK (event_kind IN ('start', 'update', 'end')),
  target_rev INTEGER NOT NULL CHECK (target_rev >= 1),
  target_event_ts INTEGER NOT NULL CHECK (target_event_ts >= 1),
  payload_json TEXT NOT NULL,
  delivery_status TEXT NOT NULL DEFAULT 'pending'
    CHECK (delivery_status IN ('pending', 'claimed', 'sending', 'accepted', 'rejected', 'unknown')),
  owner_token TEXT,
  lease_until_ms INTEGER,
  attempt_count INTEGER NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
  next_attempt_at_ms INTEGER NOT NULL,
  last_error_reason TEXT,
  created_at_ms INTEGER NOT NULL,
  updated_at_ms INTEGER NOT NULL,
  UNIQUE (user_id, device_id, fleet_instance_id, event_kind, target_rev)
);
CREATE INDEX IF NOT EXISTS idx_apns_la_outbox_due
  ON apns_live_activity_outbox(delivery_status, next_attempt_at_ms);
CREATE INDEX IF NOT EXISTS idx_apns_la_outbox_session ON apns_live_activity_outbox(session_id);
```

- **全路径操作序号完整顺序（先验绑定 + 幂等不重复写与实时权威 `should_end` 分离）+ 绑定级 `binding_token_revision` 原子递增**：
  - **执行顺序（单事务，适用于 `start` 与 `update` 全部正常与已删除分支）**：
    0. **先验当前有效绑定（置于任何幂等快返之前！）**：校验 `apns_device_installations.current_binding_id === binding_id` 与 `apns_device_policies(device_id, user_id, session_id, binding_id)` 一致，不匹配直接 `409 binding_mismatch`；
    1. **完全重放不重复写，但实时重算权威生命周期**：若 `incoming_seq === stored_max_seq` 且 `incoming_payload_hash === stored_payload_hash` → **绝不重复写令牌表、绝不递增 `binding_token_revision`**；对 `DELETE` 直接幂等返回 `200`；对 `/start-token` 返回持久化的 `start_token_last_registration_id`（若当前令牌已被 410 清除附加 `token_invalidated: true`）；**对 `/update-token` 必须基于当前 DB 实时重算 `should_end` 及最新 `state`/`rev`/`event_ts`/`content_state`**（即使原请求曾成功但令牌随后遭 410 删除且服务端已建新实例 F2，重放 F1 原请求必实时返回 `should_end: true` 及持久化的 `last_registration_id` + `token_invalidated: true`，绝不回放陈旧的 `should_end: false`！）；
    2. **严格拒绝低序与同序异载**：若 **`incoming_seq <= stored_max_seq`**（无论目标 token 行是否已被 410/对账/删除清空）→ 一律拒绝返回 **`409 stale_token_op_seq`**；
    3. **单活动永久终止**：对单活动 `update` 令牌（`apns_live_activity_token_watermarks`），若 `deleted_at_ms IS NOT NULL` → 一律拒绝返回 **`409 activity_deleted`**；
    4. **设备 `start` 令牌可恢复启用**：对设备 `start` 令牌（`apns_device_installations`），若 `start_token_deleted_at_ms IS NOT NULL` 且 `apns_device_policies.live_activity_enabled !== 1` → 拒绝 `409 live_activity_disabled`；仅当 `live_activity_enabled === 1` 且已通过第 2 步严格更高序号校验时，才允许清空 `start_token_deleted_at_ms = NULL` 重新启用；
    5. 校验业务实例归属与当前权威性；
    6. 更新高水位、`payload_hash` 与最小回执 `last_registration_id`（`start_token_last_registration_id`）、清理主键 `token` 冲突旧行，执行部分唯一索引 UPSERT；
    7. **同事务递增 `apns_device_policies.binding_token_revision = binding_token_revision + 1`**。
  ```sql
  -- start token：高水位先验通过（apns_device_installations.start_token_op_seq + payload_hash 已更新）后执行
  INSERT INTO apns_live_activity_tokens (...) VALUES (...)
  ON CONFLICT(device_id, token_kind) WHERE token_kind = 'push_to_start'
  DO UPDATE SET
    token = excluded.token, user_id = excluded.user_id, session_id = excluded.session_id,
    binding_id = excluded.binding_id, account_hash = excluded.account_hash,
    bundle_id = excluded.bundle_id, environment = excluded.environment,
    registration_id = excluded.registration_id, token_op_seq = excluded.token_op_seq,
    registered_at_ms = excluded.registered_at_ms,
    last_success_at_ms = NULL, last_error_reason = NULL,
    consecutive_bad_token_count = 0, last_bad_token_at_ms = NULL
  WHERE excluded.token_op_seq > apns_live_activity_tokens.token_op_seq;

  -- update token：高水位先验通过（apns_live_activity_token_watermarks 已更新）后执行
  INSERT INTO apns_live_activity_tokens (...) VALUES (...)
  ON CONFLICT(device_id, activity_id) WHERE token_kind = 'push_to_update'
  DO UPDATE SET
    token = excluded.token, fleet_instance_id = excluded.fleet_instance_id,
    bundle_id = excluded.bundle_id, environment = excluded.environment,
    registration_id = excluded.registration_id, token_op_seq = excluded.token_op_seq,
    registered_at_ms = excluded.registered_at_ms,
    last_success_at_ms = NULL, last_error_reason = NULL,
    consecutive_bad_token_count = 0, last_bad_token_at_ms = NULL
  WHERE excluded.token_op_seq > apns_live_activity_tokens.token_op_seq;
  ```
- **单一原子事务升级、UUID 回填、双非空触发器与会话改密迁移**：
  - 整个 v97→v98 迁移包裹在单一 `BEGIN IMMEDIATE ... COMMIT` 事务内（中途任一抛错整事务原子回滚）：
    - `apns_push_subscriptions` 新增 8 列（幂等 `ensureColumn`）：`device_id TEXT`、`binding_id TEXT`、`registration_id TEXT`、`registered_at_ms INTEGER`、`last_success_at_ms INTEGER`、`last_error_reason TEXT`、`consecutive_bad_token_count INTEGER NOT NULL DEFAULT 0`、`last_bad_token_at_ms INTEGER`；
    - 逐行调用 `crypto.randomUUID()` 回填缺失的 `registration_id`，用 JS `Date.parse(row.updated_at)` 与 `Date.parse(row.last_success_at)` 回填毫秒列（损坏值回退 `0`/`NULL` 并告警），建立 **`BEFORE INSERT` 与 `BEFORE UPDATE OF registration_id, registered_at_ms`** 双非空触发器；
    - `work_items` 新增 `version INTEGER NOT NULL DEFAULT 1`；初始化 `router_state['apns_approval_hmac_secret']` 与 `router_state['apns_approval_hmac_key_gen'] = '1'`（若不存在）；推进 `schema_version = 98`。
  - `user_sessions` `AFTER DELETE` 触发器清理会话归属的 7 张会话态表并将 `apns_device_installations.current_binding_id = NULL, revoked_at_ms = ...`（**保留安装记录与 `max_binding_epoch`**）；`src/db.ts:11557–11562` 改密替换会话同一事务内、删旧会话前同步迁移上述 7 表的 `session_id`。
- **可安全二次升级且零明文泄露的降级纪律**：
  - **首选（零数据风险）**：保留 v98，设 `APNS_LIVE_ACTIVITY_ENABLED=false` 前向热修；
  - **紧急降级至 v97（停写 + 单一 `BEGIN IMMEDIATE ... COMMIT` 事务执行 `scripts/downgrade-v98-to-v97.ts`）**：
    1. **隐私零泄露强制清理**：在删除策略表前，先原子删除所有非明确允许明文（`privacy_mode = 'redacted'`、无对应策略行、或 `full_preview_lease_until_ms` 已过期）的 `apns_push_subscriptions` 记录，并要求运维在 v97 运行期间部署含 `hidePreview` 敏感字段剥离补丁的版本且设 `APNS_HIDE_PREVIEW=true`（或暂停 APNs 发送）直至回升 v98；
    2. **保留高水位**：保留 `apns_device_installations` 并递增 `server_generation = server_generation + 1`，删除其余 6 张 v98 会话/LA 表及所有 v98 触发器（含 `apns_push_subscriptions` 双非空触发器）；
    3. 清空幸存 `apns_push_subscriptions` 的 `device_id = NULL, binding_id = NULL, registration_id = NULL, registered_at_ms = NULL, last_error_reason = NULL, last_bad_token_at_ms = NULL, consecutive_bad_token_count = 0`（严格设 `0`）；
    4. 写入 `router_state['downgraded_from_v98_at'] = nowIso` 并将 `schema_version` 置回 `97`。
  - **再次升级 v97 → v98**：单事务内检测到 `downgraded_from_v98_at` 标记时：① 全量重签 `apns_push_subscriptions.registration_id` 与毫秒时间戳；② 递增 `apns_device_installations.server_generation += 1` 且置 `current_binding_id = NULL`；③ 全量执行 `UPDATE work_items SET version = version + 1000`、轮换 `apns_approval_hmac_secret` 并递增 `apns_approval_hmac_key_gen += 1`；④ 删除 `downgraded_from_v98_at` 标记。

### 2.4 REST API 契约（100% 向后兼容）

挂载于 `src/routes/push.ts`（`authMiddleware` + `Cache-Control: private, no-store` + 拒绝 `guest`）。**全局预览策略独立解耦并完整保留既有解析语义（修复 `src/apns-push.ts:170–227` 既有缺口）**：复用现有 `parseOptionalBool()`（支持 `1`/`true`/`yes`/`on` 及大小写与首尾空白）定义 `resolveGlobalHidePreview(env) = (parseOptionalBool(env.APNS_HIDE_PREVIEW) === true)`，彻底独立于 `resolveApnsConfig(env)` 通道可用性检查——显式真值始终具有最高优先级，即使 Direct 密钥不可读且未配置 Relay，`GET /status` 仍必须如实返回 `hide_preview: true`（严禁回退 `false`！），同时保留既有 Direct（默认 `false`）与 Relay（未显式设 `false` 时默认 `true`）通道发送语义，使审批授权、普通通知、设备策略、presence、WS 与 Apple 门禁完全一致。共享策略响应 DTO **`ConfirmedDevicePolicy`**（`POST /device-bind`、`PUT /device-policy` 与客户端 Keychain `confirmedPolicySummary` 三方严格对齐全部 9 字段）：`{ policy_revision, privacy_epoch, privacy_mode, full_preview_lease_until_ms, global_hide_preview, badge_enabled, time_sensitive_enabled, live_activity_enabled, supports_versioned_work_item_actions }`（其中 `global_hide_preview` 每次响应实时取自 `resolveGlobalHidePreview(env)`）。

| 方法与路径 | 请求体 / 查询参数（Zod 严格校验） | 响应体 | 幂等、版本与兼容说明 |
| --- | --- | --- | --- |
| `POST /api/push/apns/device-bind` | `{ device_id: uuid, device_secret: hex64, account_hash: hex16, binding_epoch: int>=1, expected_server_generation?: int>=1, supports_versioned_work_item_actions?: boolean }` | `{ success: true, reused: boolean, binding_id: uuid, binding_tag: hex16, binding_epoch: int, server_generation: int, binding_token_revision: int, policy: ConfirmedDevicePolicy }` | **唯一显式绑定/改绑入口**：同 `(user_id, session_id, binding_epoch, server_generation)` 幂等复用返 `reused: true` 及完整 9 字段 `policy`（含实时 `global_hide_preview`，不删 LA 状态）；新更高 `binding_epoch` 原子清旧 7 表重建并重置 `policy_revision = 0, privacy_epoch = 1, privacy_mode = 'redacted'`；已撤销/generation 变返 `409 rebind_required`，旧会话/低 epoch 返 `409 stale_binding_epoch` |
| `PUT /api/push/apns/device-policy` | `{ device_id: uuid, device_secret: hex64, binding_id: uuid, policy_revision: int>=1, minimum_privacy_epoch?: int(1..999999999), privacy_mode: 'full'\|'redacted', badge_enabled: boolean, time_sensitive_enabled: boolean, live_activity_enabled: boolean, supports_versioned_work_item_actions?: boolean }` | `{ success: true, applied: boolean, binding_id: uuid, policy: ConfirmedDevicePolicy }` | 强校验当前安装绑定与 `minimum_privacy_epoch` 合法范围（超 `999_999_999` 返 `400`）；按 `excluded.policy_revision > apns_device_policies.policy_revision` 条件更新；单事务计算权威 `nextPrivacyEpoch = Math.max(currentPrivacyEpoch + (privacyModeChanged ? 1 : 0), requestedMinimumPrivacyEpoch ?? currentPrivacyEpoch)`（超 `999_999_999` 返 `409 rebind_required`）；**当 `privacy_epoch` 推进时，在同一 `BEGIN IMMEDIATE` 事务内同步处置旧世代实例**：① 旧远端 `start_pending` 且 Outbox 仍为 `pending`/`claimed` → 立即取消 Outbox 并用模板 C 复位 `idle`（不消耗 `start_retry_count_in_cycle`、不设冷却），若仍有活跃任务且 LA 启用立即按新 `privacy_epoch` 重新评估启动；② 旧 `start_pending` 且 Outbox 已为 `sending`/`unknown`/`accepted`、或 Outbox 已清理、或 `claim_source === 'local'` → 置 `pending_end = 1`（且有活跃任务时同步置 `restart_after_end = 1`，**绝不可被普通新任务重启清除**）进入旧实例强制收口；③ 旧世代 `active` 实例 → 收紧为 `redacted` 时发新匿名 `update` 维持匿名直至结束，放松为 `full` 且 `privacy_epoch` 推进时转 `ending(restart_after_end = 1)` 收口旧世代匿名岛并由新世代启新岛恢复明文；`full` 模式签发 7 天租约；关闭 LA 触发 `end` |
| `POST /api/push/apns/device-presence` | `{ device_id: uuid, device_secret: hex64, binding_id: uuid, foreground: boolean, visible_chat_jid?: string, visible_agent_id?: string, renew_full_preview?: boolean, expected_policy_revision?: int>=1 }` | `{ success: true, ttl_seconds: 90, full_preview_lease_until_ms, global_hide_preview: boolean }` | **默认仅续 90s 在场 TTL，绝不隐式续期明文租约**；实时返回权威 `global_hide_preview`（供客户端刷新门禁新鲜度）；仅当显式 `renew_full_preview === true` 且 `!global_hide_preview` 且服务端 `privacy_mode === 'full'` 且 `policy_revision === expected_policy_revision` 时才续期 `full_preview_lease_until_ms`；`fg→bg` 且有活跃任务时评估 Push-to-Start |
| `POST /api/push/apns/live-activity/start-token` | `{ device_id: uuid, device_secret: hex64, binding_id: uuid, start_token_op_seq: int>=1, push_to_start_token: hex(32..256), bundle_id?, environment? }` | `{ success: true, configured, mode, live_activity_supported, registration_id, token_invalidated?: boolean, start_token_op_seq, binding_token_revision }` | 严格执行 §2.3 完整顺序（先验绑定、同 seq 同载不重写且返回 `last_registration_id` + 可选 `token_invalidated`、低序或同序异载一律 `409 stale_token_op_seq`、启用中允许清 `start_token_deleted_at_ms`）；递增 `binding_token_revision` 并 upsert |
| `POST /api/push/apns/live-activity/claim` | `{ device_id: uuid, device_secret: hex64, binding_id: uuid }` | `{ fleet_instance_id: hex16, binding_tag: hex16, privacy_epoch: int, start_attempt_id: "000000000000", rev: int, event_ts: int, row_version: int, state: string, content_state: HCFleetState }` | 前台起岛排他申领：模板 B1/B2 原子 CAS `idle → start_pending(local, created_privacy_epoch = policy.privacy_epoch, expires=+60s)` + `RETURNING` |
| `POST /api/push/apns/live-activity/update-token` | `{ device_id: uuid, device_secret: hex64, binding_id: uuid, activity_id: string(1..128), fleet_instance_id: hex16, start_attempt_id: hex12, push_token: hex(32..256), token_op_seq: int>=1, bundle_id?, environment? }` | `{ success: true, configured, mode, live_activity_supported, registration_id, token_invalidated?: boolean, fleet_instance_id, created_privacy_epoch: int, rev, event_ts, row_version, binding_token_revision, state, content_state, should_end: boolean }` | 严格执行 §2.3 完整顺序（先验绑定、完全重放不重写但实时重算 `should_end` 与 `token_invalidated`、低序/异载一律 `409 stale_token_op_seq`、永久终止 `409 activity_deleted`）；**四类上报精准分流（严禁旧岛或非主活动改动权威状态行）**：① 非当前权威 `fleet_instance_id`（且不满足迟到接管）→ **保持权威状态行与 Outbox 完全不变**，仅回 `should_end: true`；② 当前权威实例的非主 `activity_id`（`primary_activity_id != null && primary_activity_id != activity_id`）→ **保持主活动状态行、`row_version`、`primary_activity_id` 与 Outbox 完全不变**，仅回 `should_end: true`；③ 当前权威实例的合法主活动但 `created_privacy_epoch != policy.privacy_epoch` / `live_activity_enabled != 1` / `pending_end == 1` → 模板 A 转 `ending`（有活跃任务且 LA 启用置 `restart_after_end = 1`）并回 `should_end: true`；④ 当前权威实例的合法主活动且世代/策略有效 → 正常接管或轮换，回 `should_end: false` |
| `POST /api/push/apns/live-activity/reconcile` | `{ device_id: uuid, device_secret: hex64, binding_id: uuid, reconciliation_gen: int>=1, observed_row_version: int>=0, observed_binding_token_revision: int>=0, active_activities: Array<{ activity_id: string, fleet_instance_id: hex16 }> }` | `{ success: true, removed: number, deferred_pending_start: boolean, row_version: int, binding_token_revision: int, should_end_activity_ids: string[] }` | **持久化在 `apns_device_policies` 的绑定级权威对账**：① 同 `reconciliation_gen` 同 `payload_hash` 直接幂等返回缓存 `last_reconcile_response_json`；② 同 gen 异载或低 gen 返 `409 stale_reconciliation_gen`；③ 严格要求 `observed_row_version === current_row_version && observed_binding_token_revision === current_binding_token_revision`；④ 保护未过期远端 `start_pending`；**对既非当前权威实例又不满足迟到接管条件的旧岛（即便墓碑已过期！）一律纳入 `should_end_activity_ids` 强制收口**；对已通过双边界严格相等校验且确认 `ending` 实例不在存活集的权威对账，直接完结 `ending → idle` |
| `GET /api/push/apns/live-activity/snapshot` | Query `?device_id=<uuid>&binding_id=<uuid>`（Header `X-HC-Device-Secret: <hex64>`） | `{ fleet_instance_id: hex16\|null, created_privacy_epoch: int\|null, binding_tag, policy_privacy_epoch: int, rev, event_ts, row_version, binding_token_revision, state, content_state }` | 首次尚无状态行明确返 `{ state: 'idle', row_version: 0, fleet_instance_id: null, created_privacy_epoch: null, binding_token_revision, ... }`；作为 `/reconcile` 前置基线 |
| `DELETE /api/push/apns/live-activity/token` | **严格 Zod `discriminatedUnion('scope', ...)`**：<br>- `scope:'activity'`：`fleet_instance_id` + (`reason:'claim_aborted'` 必传 `start_attempt_id` + `expected_row_version`，无 `activity_id`；其余 `ended`/`user_dismissed` 必传 `activity_id` + `token_op_seq`)<br>- `scope:'token'`：`token_kind` + `registration_id` + (`token_op_seq` 或 `start_token_op_seq`)<br>- `scope:'device'`：`delete_op_id: uuid` + `expected_binding_token_revision` + `reason:('sign_out'\|'disabled')` | `{ success: true, removed: number, binding_token_revision: int }` | 先判重放幂等（`scope:'device'` 核对 `apns_device_policies.last_device_delete_op_id` 直接返缓存响应，避免重试因版本推进误报 409；其余核对同 seq/同载），再验边界更新高水位、`deleted_at_ms` 并递增 `binding_token_revision` |
| `POST /api/push/apns/register` & `/unregister`（兼容扩展） | 新客户端 `/register` 必带 `device_id + device_secret + binding_id`；`/unregister` 必带 `device_secret + binding_id + registration_id` | `/register` 返回 `{ registration_id, device_bind_supported: true }` | 旧协议（无 `binding_id`）仅可操作 `binding_id IS NULL` 行，遇已绑定行返 `409 device_token_bound`；同绑定重复注册幂等保原 `registration_id` 与错误计数 |
| `GET /api/push/apns/status`（兼容扩展） | 无 | 保留全部旧字段（`last_success_at` 双写 ISO-8601）；新增 `device_bind_supported: true`、`live_activity_*` 诊断字段 | 老客户端忽略未知键；新客户端据此做显式能力探测（非 200 错误绝不降级至旧注册协议） |

### 2.5 `accountHash`、完整 SQL CAS 状态矩阵、独立设备 WS、内嵌 Golden Fixture 与诚实隐私契约

1. **`accountHash` 与 `bindingTag` 冻结规范**：
   ```text
   normalizedServerURL = ServerURLPolicy.normalize(serverURL)     // HappyClawCore
   userId              = authenticatedUser.id.trim()              // 服务端稳定 UserPublic.id，严禁 username
   accountHash         = lowercaseHex(SHA256(UTF8(normalizedServerURL + "\n" + userId))[0..<8])
   bindingTag          = lowercaseHex(SHA256(UTF8(binding_id))[0..<8]) // 原始 digest 前 8 字节转 16 位小写 hex
   ```
   - 固定跨端测试向量：`accountHash("https://example.com", "u42") = "096ef27f70ecc78e"`；`bindingTag("11111111-2222-4333-8444-555555555555") = "cf4c4732fd3b8f8a"`。
   - **包边界与避坑红线**：`AccountIdentityKey` 位于 `HappyClawSession`、`ServerURLPolicy` 位于 `HappyClawCore`——调用方在 Session/Features 层完成规范化并计算 `accountHash` 后再传入 `HappyClawKit`（Kit 绝不反向依赖 Core/Session）；严禁取 `session.descriptor.identity?.directoryName`（其使用 `username`）。

2. **四套完整可执行 SQL CAS（统一 `RETURNING`）+ Outbox 6 态完整恢复机 + 完整状态×事件决策矩阵**：
   - 所有状态迁移均在单一 `BEGIN IMMEDIATE ... COMMIT` 事务内执行（驱动使用 `.get()`/`.all()` 读取 `RETURNING` 行，绝不误作 `.run()`），统一返回 `row_version, last_rev, last_event_ts`（模板 C 保持 `last_rev`/`last_event_ts` 不变）供同事务 Outbox、REST 响应与 WS 推送共同使用：
   - **模板 A — 同实例内容发布 CAS（三维严格单调 + 支持 `restart_after_end` + 激活/迟到接管双分支条件清零重试与冷却）**：
     ```sql
     UPDATE apns_live_activity_device_state
     SET state = :next_state,
         primary_activity_id = COALESCE(:primary_activity_id, primary_activity_id),
         restart_after_end = :next_restart_after_end,
         start_retry_count_in_cycle = CASE
           WHEN state IN ('idle', 'start_pending') AND :next_state = 'active' THEN 0
           ELSE start_retry_count_in_cycle
         END,
         next_start_allowed_at_ms = CASE
           WHEN state IN ('idle', 'start_pending') AND :next_state = 'active' THEN NULL
           ELSE next_start_allowed_at_ms
         END,
         last_rev = :next_rev,
         last_event_ts = :next_ts,
         row_version = row_version + 1,
         updated_at_ms = :now
     WHERE user_id = :user AND device_id = :device AND session_id = :session AND binding_id = :binding
       AND fleet_instance_id = :expected_instance AND state = :expected_state
       AND (:expected_activity_id IS NULL OR primary_activity_id IS NULL OR primary_activity_id = :expected_activity_id)
       AND row_version = :expected_row_version AND last_rev < :next_rev AND last_event_ts < :next_ts
     RETURNING row_version, last_rev, last_event_ts;
     ```
   - **模板 B1 — 首次建行 CAS（仅当应用层已确认无状态行且 `expected_row_version === 0` 时执行，写入 `created_privacy_epoch`）**：
     ```sql
     INSERT OR IGNORE INTO apns_live_activity_device_state (
       user_id, device_id, session_id, binding_id, state, claim_source,
       fleet_instance_id, created_privacy_epoch, primary_activity_id, instance_started_at_ms,
       last_rev, last_event_ts, row_version, start_attempt_id, start_expires_at_ms,
       next_start_allowed_at_ms, start_retry_count_in_cycle, last_timed_out_instance_id,
       last_timed_out_attempt_id, late_accept_until_ms, pending_end, restart_after_end,
       end_retry_count, end_unconfirmed_until_ms, user_dismissed_instance_id, updated_at_ms
     ) VALUES (
       :user, :device, :session, :binding, 'start_pending', :claim_source,
       :new_instance, :policy_privacy_epoch, NULL, :now,
       1, :next_ts, 1, :start_attempt_id, :start_expires_at_ms,
       NULL, 0, NULL, NULL, NULL, 0, 0,
       0, NULL, NULL, :now
     )
     RETURNING row_version, last_rev, last_event_ts;
     ```
   - **模板 B2 — 已有 `idle` 行启动新实例 CAS（SQL 原生校验 `session_id` + `binding_id` + `row_version` + 隔离期 + 远端冷却与重试预算）**：
     ```sql
     UPDATE apns_live_activity_device_state
     SET state = 'start_pending',
         claim_source = :claim_source,
         fleet_instance_id = :new_instance,
         created_privacy_epoch = :policy_privacy_epoch,
         primary_activity_id = NULL,
         instance_started_at_ms = :now,
         last_rev = 1,
         last_event_ts = MAX(:next_ts, last_event_ts + 1),
         row_version = row_version + 1,
         start_attempt_id = :start_attempt_id,
         start_expires_at_ms = :start_expires_at_ms,
         start_retry_count_in_cycle = CASE
           WHEN :is_timeout_retry = 1 THEN start_retry_count_in_cycle + 1
           ELSE start_retry_count_in_cycle
         END,
         last_timed_out_instance_id = NULL,
         last_timed_out_attempt_id = NULL,
         late_accept_until_ms = NULL,
         pending_end = 0,
         restart_after_end = 0,
         end_retry_count = 0,
         end_unconfirmed_until_ms = NULL,
         updated_at_ms = :now
     WHERE user_id = :user AND device_id = :device AND session_id = :session AND binding_id = :binding
       AND state = 'idle' AND row_version = :expected_row_version
       AND (end_unconfirmed_until_ms IS NULL OR end_unconfirmed_until_ms <= :now)
       AND (
         :claim_source = 'local'
         OR (
           (next_start_allowed_at_ms IS NULL OR next_start_allowed_at_ms <= :now)
           AND start_retry_count_in_cycle < 1
         )
       )
     RETURNING row_version, last_rev, last_event_ts;
     ```
   - **模板 C — 纯元数据 / 复位迁移 CAS（保持 `last_rev`/`last_event_ts` 不变，显式复位启动字段并统一 `RETURNING`）**：
     ```sql
     UPDATE apns_live_activity_device_state
     SET state = :next_state,
         claim_source = :next_claim_source,
         primary_activity_id = :next_primary_activity_id,
         start_attempt_id = :next_start_attempt_id,
         start_expires_at_ms = :next_start_expires_at_ms,
         pending_end = :next_pending_end,
         restart_after_end = :next_restart_after_end,
         end_retry_count = :next_end_retry_count,
         end_unconfirmed_until_ms = :next_end_unconfirmed_until_ms,
         next_start_allowed_at_ms = :next_start_allowed_at_ms,
         start_retry_count_in_cycle = :next_retry_count_in_cycle,
         last_timed_out_instance_id = :next_timed_out_instance_id,
         last_timed_out_attempt_id = :next_timed_out_attempt_id,
         late_accept_until_ms = :next_late_accept_until_ms,
         user_dismissed_instance_id = :next_dismissed_id,
         row_version = row_version + 1,
         updated_at_ms = :now
     WHERE user_id = :user AND device_id = :device AND session_id = :session AND binding_id = :binding
       AND state = :expected_state AND row_version = :expected_row_version
       AND (:expected_instance IS NULL OR fleet_instance_id = :expected_instance)
     RETURNING row_version, last_rev, last_event_ts;
     ```
     - **跨实例字段与额外重试预算契约（确保首次失败后恰好允许 1 次额外重试）**：复位回 `idle` 必清 `claim_source`/`primary_activity_id`/`start_attempt_id`/`start_expires_at_ms`/`pending_end`/`restart_after_end`/`end_retry_count`；**`start_retry_count_in_cycle` 严格定义为「本活跃周期内已实际发起的额外重试次数」**：① 首次启动时保持 `0`；② 首次超时时仅置 `next_start_allowed_at_ms = now + 900_000`（15m 冷却），**不递增 `start_retry_count_in_cycle`**；③ 15m 冷却到期后由 5s 周期巡检定时器（扫描 `next_start_allowed_at_ms <= now && state = 'idle'` 且仍有活跃任务的后台设备，或关键跃迁/前后台切换）触发额外重试，此时模板 B2 置 `:is_timeout_retry = 1` 将 `start_retry_count_in_cycle` 原子推至 `1`；④ 若该次额外重试再次超时，本轮不再自动重试直至活跃任务彻底归零（`>0→0`）或一次成功进入 `active` 后才重置为 `0`！`user_dismissed_instance_id` 同样仅在活跃归零后再 `0→>0` 清零；任一模板 `RETURNING` 为空重读 DB 重算动作，最多重试 2 次。
   - **Outbox 6 态完整恢复机、业务有效性原子守卫与 Rollout Dispatcher 所有权**：
     - **Rollout 所有权（`src/rollout.ts:116, 124, 499–500` & `src/index.ts:21237, 21448–21460`）**：仅 `role === 'active'` 实例运行 Outbox Dispatcher；`standby` 不启 Dispatcher；`draining` 立即停止领取新行，仅等待已有 `sending` 流收尾或交由新 `active` 接管恢复（注意：`src/rollout.ts:499–500` 在 `activateFromStandby` 返回后才设置 `currentRole = 'active'`，因此须在激活钩子/激活完成处显式启动 Dispatcher，绝不依赖在钩子内部检查 `getRole() === 'active'` 导致漏启！）。
     - **单次领取唯一 `claim_token` + 原子领取（含过期 `claimed` 重领）**：每次领取尝试生成全新 UUIDv4 `claim_token`（绝不复用进程 ID，防同进程二次领取被旧异步任务干扰）：
       ```sql
       UPDATE apns_live_activity_outbox
       SET delivery_status = 'claimed', owner_token = :claim_token,
           lease_until_ms = :now + 30000, updated_at_ms = :now
       WHERE id = :id
         AND ((delivery_status = 'pending' AND next_attempt_at_ms <= :now)
              OR (delivery_status = 'claimed' AND lease_until_ms <= :now))
       RETURNING id, owner_token, lease_until_ms;
       ```
     - **发前所有权 + 业务有效性原子门禁（单一 `BEGIN IMMEDIATE` 事务，绝不投递已超时/任务清零/取消/替代/旧世代的失效事件！）**：
       ```sql
       -- start 发送权 SQL（必须同时满足：当前有效远端 start_pending、pending_end=0、实例与尝试 ID 匹配、未过期、LA 已启用、privacy_epoch 一致且未命中墓碑）
       UPDATE apns_live_activity_outbox
       SET delivery_status = 'sending', attempt_count = attempt_count + 1, updated_at_ms = :now
       WHERE id = :id AND delivery_status = 'claimed'
         AND owner_token = :claim_token AND lease_until_ms > :now
         AND event_kind = 'start'
         AND EXISTS (
           SELECT 1 FROM apns_live_activity_device_state s
           JOIN apns_device_policies p ON p.device_id = s.device_id AND p.binding_id = s.binding_id
           WHERE s.user_id = apns_live_activity_outbox.user_id
             AND s.device_id = apns_live_activity_outbox.device_id
             AND s.session_id = apns_live_activity_outbox.session_id
             AND s.binding_id = apns_live_activity_outbox.binding_id
             AND s.state = 'start_pending' AND s.claim_source = 'remote'
             AND s.pending_end = 0
             AND s.fleet_instance_id = apns_live_activity_outbox.fleet_instance_id
             AND s.start_attempt_id = apns_live_activity_outbox.start_attempt_id
             AND s.start_expires_at_ms > :now
             AND p.live_activity_enabled = 1
             AND s.created_privacy_epoch = p.privacy_epoch
         )
         AND NOT EXISTS (
           SELECT 1 FROM apns_live_activity_tombstones t
           WHERE t.user_id = apns_live_activity_outbox.user_id
             AND t.device_id = apns_live_activity_outbox.device_id
             AND t.fleet_instance_id = apns_live_activity_outbox.fleet_instance_id
             AND t.expires_at_ms > :now
         )
       RETURNING id;
       ```
       - 同理，`update` 须满足 `EXISTS (s.state = 'active' AND s.fleet_instance_id = outbox.fleet_instance_id AND s.binding_id = outbox.binding_id AND s.last_rev = outbox.target_rev AND p.live_activity_enabled = 1)`；`end` 须满足 `EXISTS (s.state = 'ending' AND s.fleet_instance_id = outbox.fleet_instance_id AND s.binding_id = outbox.binding_id)`；若业务有效性已失效，同事务直接删除该 `claimed` Outbox 行且不发推；业务状态使旧实例失效时（超时、关闭、用户关岛、墓碑、改绑、世代推进）亦同事务清理对应 `pending`/`claimed` Outbox 行。
       - **`start` 唯一合并 `apns-expiration` 公式（禁止与租约截断互相覆盖）**：
         ```typescript
         const expiration = Math.min(
           nowSec + 600,
           Math.floor(startExpiresAtMs / 1000),
           isPlaintext ? Math.floor(fullPreviewLeaseUntilMs / 1000) : Number.POSITIVE_INFINITY,
         );
         ```
         若计算后 `expiration <= nowSec`：因启动窗口过期直接取消，因明文租约到期则即时重编为匿名载荷以 `min(nowSec + 600, floor(startExpiresAtMs / 1000))` 发送。
     - **响应落库与业务迁移同事务**：所有 APNs 完成回调须校验 `owner_token = :claim_token AND delivery_status = 'sending'`，并在**同一 `BEGIN IMMEDIATE ... COMMIT` 事务内**更新 `delivery_status = 'accepted' | 'rejected'` 与推进业务状态机（随后清理完成行）。
     - **完整 6 态持久化恢复表（覆盖全部 6 个 `CHECK` 枚举值）**：

| 持久 `delivery_status` | 租约到期、进程重启或状态变化后的确定性恢复与清理动作 |
| --- | --- |
| `pending` | 正常按 `next_attempt_at_ms <= now` 参与原子领取；对应业务实例失效时同事务清理 |
| `claimed`（`lease_until_ms <= now`） | 尚未获准物理写入 HTTP/2，由新 `claim_token` 原子重领；旧 owner 的 `claimed → sending` SQL 必返回 0 行而被拒 |
| `sending` + `start` | 转为 `unknown`（**严禁盲重发 `start`！**进入对账等待） |
| `sending` + `end` | `end` 天然幂等，回退 `pending` 按 `max(backoff(5s/15s/45s), retryAfterMs)` 最多重试 3 次 |
| `sending` + `update` | 已被更高 `target_rev` 替代直接清理，否则丢弃等待下次合并 |
| `unknown` | ① 启动尝试尚未过期 → 保持 `unknown` 等待 `/update-token` 或超时（二次崩溃重启继续保持 `unknown` 绝不重发）；② 已成功接管转 `active` → 同事务清理 `unknown`；③ 已超时但在 `late_accept_until_ms` 窗口内 → 保留 `device_state` 迟到凭据并禁止重发；④ 迟到窗口到期、被新实例替代、绑定撤销或策略禁用 → 终止恢复并清理 `unknown` |
| `accepted` / `rejected` | 启动扫描幂等完成未收尾的对应业务状态迁移后清理行 |

   - **完整状态×事件决策矩阵（含权威单岛收口与 5 类终结语义）**：

| 当前状态 | 触发事件 | 确定性动作（执行 / 忽略 / 拒绝 / 延迟）与字段复位 |
| --- | --- | --- |
| `idle` | 前台 `/claim` | 模板 B1/B2（`claim_source='local'`）：`idle → start_pending(created_privacy_epoch = policy.privacy_epoch, start_attempt_id="000000000000", expires=+60s, rev=1)` 排他占位 |
| `idle` | 活跃 `0→>0`、presence `fg→bg`、或 5s 巡检发现 `next_start_allowed_at_ms <= now` 且仍有活跃任务的后台设备（`live_activity_enabled=1` 且有 start token） | 模板 B1/B2（`claim_source='remote'`；冷却到期重试传 `:is_timeout_retry = 1` 原子推至 `start_retry_count_in_cycle = 1`）：`idle → start_pending(created_privacy_epoch = policy.privacy_epoch, expires=+600s, rev=1)` + 同事务写 `outbox('start', pending)` |
| `idle` | 迟到 `/update-token` | 命中 `tombstones` 或 `binding_id` 不匹配 → 回 `should_end: true`；**仅当同时满足** `fleet_instance_id == last_timed_out_instance_id`、`start_attempt_id == last_timed_out_attempt_id`、`now <= late_accept_until_ms`、未建后继实例、**当前仍有活跃任务（`activeCount > 0`）**、`p.live_activity_enabled === 1`、`s.created_privacy_epoch === p.privacy_epoch` 且无取消意图时，模板 A/C 接纳为 `active`（同步清 `start_retry_count_in_cycle = 0`、`next_start_allowed_at_ms = NULL` 与对应 `unknown` Outbox）；若已超时且任务已清零禁止接管直接返 `should_end: true` |
| `start_pending` | APNs 确定拒收 `start`（400/410/413）或本地 `/claim` 失败（`DELETE scope='activity', reason='claim_aborted'`）或关闭开关 | 模板 C 复位至 `idle`（全清启动字段）并同事务清理该实例 `pending`/`claimed`/`unknown` Outbox；关闭开关后迟到 `/update-token` 回 `should_end: true` |
| `start_pending` | 合法 `/update-token`（匹配 `fleet_instance_id` + `start_attempt_id`） | 先校验 **`s.created_privacy_epoch === p.privacy_epoch && p.live_activity_enabled === 1`**：不满足或 `pending_end=1` → 模板 A 转 `ending`（若有活跃任务且 LA 启用置 `restart_after_end = 1`）+ 同事务写 `outbox('end')` 并回 `should_end: true`；均满足且 `pending_end=0` → 模板 A/C 转 `active(primary_activity_id)` 原子清零重试预算与冷却并清对应 Outbox |
| `start_pending` | 任务清零（`>0→0`） / 未过期前再启动 | **覆盖全部 Outbox 存在与不存在路径**：① 远端 Outbox 仍存在且为 `pending`/`claimed`（尚未物理发送）→ 同事务取消删除 Outbox 并以模板 C 直接复位 `idle`（不建立迟到接管资格）；② 远端 Outbox 为 `sending`/`unknown`/`accepted`、**或远端 Outbox 已在 APNs 200 后清理但仍处 `start_pending`**、**或 `claim_source === 'local'` 尚未收到 `claim_aborted`** → 模板 C 置 `pending_end=1`（待 `/update-token` 到达后立即转 `ending` 回 `should_end: true`）；③ 未过期前新任务再启动**仅当 `s.created_privacy_epoch === p.privacy_epoch && p.live_activity_enabled === 1`** 时才允许模板 C 清除 `pending_end=0` 复用同一实例（隐私世代推进所置的 `pending_end=1` 绝不可被普通新任务重启清除！） |
| `start_pending` | `now > start_expires_at_ms` | 模板 C 复位 `idle`（全清活跃启动字段），同事务清理该实例未发送的 `pending`/`claimed` Outbox，保留迟到凭据 **`last_timed_out_instance_id`、`last_timed_out_attempt_id`、`late_accept_until_ms = now + 300_000`**，并写入 `next_start_allowed_at_ms = now + 900_000`（**首次超时不增加 `start_retry_count_in_cycle`**，从而允许冷却到期后恰好发起 1 次额外重试！） |
| `active` | 活跃变化 / 210s `stale-date` 续期 / 同实例主活动 token 轮换 | 正常更新：模板 A 推进 `(last_rev+1, next_ts)` 发 `update`；主活动轮换：更新 token 表并递增 `binding_token_revision`；**同实例意外上报第二个非主 `activity_id`**：立即回 `should_end: true` |
| `active` | 活跃清零、关闭开关或 `now - instance_started_at_ms >= 7.5h`（ActivityKit 8h 寿命） | 模板 A 转 `ending`（7.5h 且仍有活跃任务时同条模板 A 置 `restart_after_end = 1`）+ 同事务清理旧 `update` Outbox 并写 `outbox('end')` |
| `active` / `start_pending` | 用户关岛（`DELETE scope='activity', reason='user_dismissed'`） | 校验 `fleet_instance_id`，写 `tombstones(15m)` 与 `user_dismissed_instance_id`，同事务清理该实例 `pending`/`claimed`/`unknown` Outbox，模板 C 转 `ended → idle` 全复位，抑制自动拉起直至活跃彻底清零后再 `0→>0` |
| `active` | `update` 收到匹配当前 `registration_id` 的 410（且 SQL `DELETE changes > 0`） | 模板 C 复位 `idle` 并递增 `binding_token_revision`；若仍有活跃任务，按 `next_start_allowed_at_ms`（15m）与 `start_retry_count_in_cycle < 1` 允许最多 1 次额外 Push-to-Start |
| `ending` | 期间新任务启动 | 模板 C 置 `restart_after_end = 1`（延迟至旧岛终结闭环后再启新实例） |
| `ending` | `outbox('end')` 5 类终结语义与诚实单岛降级契约 | 明确区分 5 类证据：① **APNs 200 接受**（仅代表 Apple 接收投递，不等于设备已执行 `Activity.end`）；② **APNs 410 令牌失效**；③ **设备明确上报 `DELETE reason='ended'`**；④ **设备通过严格双边界 `/reconcile` 存活集确认该实例不存在**；⑤ **旧活动达 8 小时系统寿命上限**。<br>- 收到匹配最新 `registration_id` 的 **200 / 410** 或设备确认 ③ / ④（若旧 `registration_id` 返回时已轮换新 token 立即补发 `end`）：写 `tombstones(15m)`、删 `outbox`、模板 C 转 `ended → idle` 全复位，若 `restart_after_end == 1` 且仍有活跃任务拉起新实例；<br>- **终止投递失败（400/403/413）或终止结果未知（重试耗尽 / `unknown`）**：优先等待设备 `/reconcile` 确认（④）或 8 小时系统寿命上限（⑤）；为防止离线设备长时间无新岛，采用有界 15 分钟隔离期 `end_unconfirmed_until_ms = min(instance_started_at_ms + 8h, now + 15m)` 后复位 `idle`——**如实声明降级契约**：在 15 分钟至旧岛 8 小时到期之间，极端离线设备上可能短暂存在旧岛与新岛共存，客户端一旦恢复联网触发 `/reconcile` 或上报旧岛 token，服务端按**当前权威实例唯一性原则**（即便 15m 墓碑已过期！）立即对所有非权威旧岛返回 `should_end` 强制收口为单岛。 |
| 任意状态 | 命中 `tombstones` / 非权威旧实例的 `/update-token` 或 `/reconcile` | **权威单岛原则**：仅当前权威 `fleet_instance_id` 及其 `primary_activity_id`（或处于 `late_accept_until_ms` 内匹配 `last_timed_out_instance_id` 的迟到接管实例）允许存活；其他任何旧实例（无论墓碑是否过期）一律返回 `should_end: true` / 纳入 `should_end_activity_ids`。`/reconcile` 持久化于 `apns_device_policies`（同 gen 同载直接返缓存响应），保护未过期远端 `start_pending`；对已通过双边界严格相等校验且确认 `ending` 实例不在存活集的权威对账，直接完结 `ending → idle` |

3. **独立设备定向 WS 发送（严禁经过 `safeBroadcastLocal` / `safeBroadcast`）与四类真实事件源**：
   - **独立发送函数**：`src/web.ts` 新增专用 `sendToBoundDeviceSockets({ userId, sessionId, deviceId, bindingId, payload })`，直接遍历匹配已握手认证（`X-HC-Device-Id`、`X-HC-Device-Secret`、`X-HC-Binding-Id`，绝不写日志）的本地 WS 连接并发送——发前复核当前设备绑定与会话有效，**绝不调用 `safeBroadcastLocal` 或 `safeBroadcast`**（天然绕开 `wsResumeBuffer.record` 与 rollout 总线广播）；未绑定连接绝不收到 `fleet_snapshot`。
   - **WS `fleet_snapshot` 精确 JSON 契约**（WS 顶层 camelCase，含实时 `globalHidePreview` 供客户端感知全局隐私策略变化；REST 响应顶层 snake_case，`FleetSnapshotWireFrame` 双套 `CodingKeys`；内部 `contentState`/`content_state` 统一 camelCase）：
     ```json
     {"type":"fleet_snapshot","fleetInstanceId":"f1a2b3c4d5e60718","createdPrivacyEpoch":1,"bindingTag":"cf4c4732fd3b8f8a","globalHidePreview":false,"rev":42,"eventTs":1766880000,"state":"active","contentState":{"done":1,"eventTs":1766880000,"failed":0,"items":[],"needsYou":0,"redacted":false,"rev":42,"v":2,"working":2}}
     ```
   - **四类真实只读事件源（重启从 DB + 活跃任务表初始化重建）**：① `broadcastAgentStatus`/`broadcastRunnerState`；② `broadcastStreamEvent`（仅 `task_start|task_updated|task_notification|todo_update|status`，严禁 `text_delta`/`thinking_delta`/`tool_progress`）；③ `broadcastWorkItemEvent`（直接复用 `deriveWorkStage`）；④ **`AskUserQuestion` 共享投影**：从 `src/routes/inbox.ts` 抽取共享 `listPendingQuestionsForUser` 供 Fleet 复用，在消息落库、用户回答、turn interrupt、session reset 与权限变更点统一触发 `fleetDirty(userId)` 失效重算。
   - **发送节奏与分数策略**：高优即时（1.5s 微合批：`needsYou`↑、`failed`↑、`0→>0`、`>0→0`、Workflow 阶段切换≥15s）；常规 45s 合并；活跃无变化每 210s 续期 `stale-date`（`timestamp + 300`）；`relevance-score`（`needsYou`: 100 / `failed`: 85 / `working`: 75 / `done`: 40 / `end`: 0）；`dismissal-date`（有 `done`/`failed`: `+180` / 其余立即）；每用户上限 20 台设备，每设备 1 条 start + 最多 2 条 update。

4. **完整 Wire Schema、6 份递归 sorted-key 规范 Golden Fixtures（含 `privacyEpoch`，Node.js 逐字节复算通过）与 5 阶段裁剪**：

| 字段 | JSON 类型 | 合法范围与 Swift 解码/容错规则 |
| --- | --- | --- |
| `v` | integer | 当前 `2`；未知 `v > 2` 禁显明文 `items`，仅展示安全计数摘要 |
| `rev` | integer | `0 ... 9_007_199_254_740_991`，同实例严格递增 |
| `eventTs` | integer | Unix 秒 `Int64`（`0 ... 4_102_444_800`） |
| `needsYou` / `working` / `failed` / `done` | integer | 非负 `Int`（`0 ... 9999`，缺省 `0`） |
| `redacted` | boolean | **缺失/null/非布尔一律默认 `true`（fail-closed）** |
| `items` | array | 最多 4 条；同 `id` 确定性保留高优先级（小 `sortRank` → 最早 `since` → 字典序） |
| `avatarLook` | object \| omitted | 可选 `{ style, accent, scheme }`；缺失保持 `nil` |
| `items[].id` / `kind` / `title` / `place` / `detail` / `workflowPhase` / `since` / `deepLink` / `isBackground` / `progress` | string / int / bool / obj | `kind`: `'question'\|'approval'\|'blocked'\|'working'\|'failed'\|'done'\|'unknown'`；`title`≤48字/96B、`place`≤36字/64B、`detail`≤64字/128B、`workflowPhase`≤24字/48B（字素簇截断）；`since`: `Int64?`；`deepLink`: 仅 `HCSystemRoute.parse` 白名单（超 256 B 回退 `happyclaw://pending`）；`progress`: `total<=0` 置 `nil` |
| `attributes`（仅 `start`） | `{ accountHash, bindingTag, fleetInstanceId, privacyEpoch, startAttemptId }` | 固定 5 字段递归 sorted-key 紧凑 JSON（`privacyEpoch` 严格限定 **`1 ... 999_999_999`**，超界触发 `409 rebind_required` 受控重绑）：`privacyEpoch=1` 为 **152 B**，上限 `999_999_999` 恰好 **160 B ≤ 160 B** 硬限！本地启动 `startAttemptId = "000000000000"`，远端随机非零 12-hex |

   - **6 份唯一规范 Golden Fixtures（统一经同一递归 sorted-key canonical JSON 生成器产出，省略可选 `nil` 字段，Node.js 逐字节复算通过，双端分别入库 `tests/fixtures/apns-fleet-golden.json` 与 `Packages/HappyClawCore/Tests/HappyClawCoreTests/Fixtures/apns-fleet-golden.json` 并声明 `.copy("Fixtures")`）**：
     - 明文基准核心对象（`attributes` 152 B、`sampleState` 389 B、`alert` `{"body":"2 项任务正在执行","title":"HappyClaw"}` 54 B、`relevance-score: 75`）：
       ```json
       {"attributes":{"accountHash":"096ef27f70ecc78e","bindingTag":"cf4c4732fd3b8f8a","fleetInstanceId":"f1a2b3c4d5e60718","privacyEpoch":1,"startAttemptId":"a1b2c3d4e5f6"},"sampleState":{"done":1,"eventTs":1766880000,"failed":0,"items":[{"deepLink":"happyclaw://session?workspace=w1&id=s42","detail":"Running unit tests (3/5)","id":"wf:w1:s42","isBackground":true,"kind":"working","place":"happyclaw-apple","progress":{"done":3,"total":5},"since":1766879700,"title":"Build & verify widgets","workflowPhase":"Verify"}],"needsYou":0,"redacted":false,"rev":42,"v":2,"working":2}}
       ```
     - 完整规范匿名整包（递归 sorted-key，`"attributes"` 在 `"attributes-type"` 之前：`redacted-start.json` = **513 B**，`redacted-update.json` = **220 B**，`needsYou: 1` → `relevance-score: 100`，`alert.body = "有任务需要查看"`）：
       ```json
       {"aps":{"alert":{"body":"有任务需要查看","title":"HappyClaw"},"attributes":{"accountHash":"096ef27f70ecc78e","bindingTag":"cf4c4732fd3b8f8a","fleetInstanceId":"f1a2b3c4d5e60718","privacyEpoch":1,"startAttemptId":"a1b2c3d4e5f6"},"attributes-type":"HCFleetActivityAttributes","content-state":{"done":0,"eventTs":1766880000,"failed":0,"items":[],"needsYou":1,"redacted":true,"rev":1,"v":2,"working":1},"event":"start","input-push-token":1,"relevance-score":100,"stale-date":1766880300,"timestamp":1766880000}}
       ```
       ```json
       {"aps":{"content-state":{"done":0,"eventTs":1766880000,"failed":0,"items":[],"needsYou":1,"redacted":true,"rev":1,"v":2,"working":1},"event":"update","relevance-score":100,"stale-date":1766880300,"timestamp":1766880000}}
       ```
     - **6 份 Fixture 精确字节表**：① `start.json` = **795 B**；② `update.json` = **500 B**；③ `end.json`（`endState` 110 B + `dismissal-date: 1766880480` + `relevance-score: 0`）= **221 B**；④ `redacted-start.json` = **513 B**；⑤ `redacted-update.json` = **220 B**；⑥ `max-budget-start.json`（`content-state` 满 3072 B 含最大数字位数 `rev: 9007199254740991`, `counts: 9999`, `eventTs: 4102444800`, `relevance-score: 100`）= **3479 B**（< 3900 B，余量 421 B；距 APNs 4096 B 硬限余量 617 B）。双端单测区分字节完全相等测试与 JSON 语义等价测试，并覆盖 CJK/ZWJ/转义边界。
   - **5 阶段裁剪顺序与三级保底**：`content-state <= 3072 B`（① `detail` → ② `place`/`workflowPhase` → ③ `title` 48/24/12 B + `deepLink` 折叠 → ④ `id` 缩短 → ⑤ 弹出尾部 item）→ 整包 `<= 3900 B`（先裁剪 `alert.body <= 140 B`，再以 `2400 B` 重算 state）→ 最小计数兜底（仍超则拒发并告警；普通 `alert` 同步执行 `<= 3900 B` 校验；本地校验 `attributes + contentState <= 3584 B`）。

5. **统一诚实隐私矩阵（4 KiB 门禁 + 实例级 `privacyEpoch` + Keychain 持久化下界）**：

| 设备 / 服务端状态 | App Group 快照 & Widget | 远端普通通知 | 远端 / 本机 Live Activity |
| --- | --- | --- | --- |
| 未开启 App Lock、未开 `APNS_HIDE_PREVIEW` 且租约有效 | 明文展示（视图期复核门禁与租约） | 明文（7 天显式续期租约，`apns-expiration` 受租约截断）；支持 V2 能力时可用 `HC_WORK_ITEM_APPROVAL_V2` | 明文 `redacted: false`（须满足 `attributes.privacyEpoch >= minAllowedPrivacyEpoch` 且命中白名单） |
| **在线开启 App Lock（或已同步 `redacted`）** | **门禁立即收紧并匿名持久化** | **服务端发前复核立即匿名（无 V2 审批按钮）** | **服务端与本机递增 `privacyEpoch` + 本机拉黑并清白名单** |
| **离线开启 App Lock（尚未连网送达策略 PUT）** | **本机门禁立即收紧匿名（写失败则 `unlink` 删旧文件）** | **⚠️ 如实声明有界窗口**：客户端立即停止在 presence 传 `renew_full_preview: true`，旧明文租约至多在剩余有效期内自动失效（联机后补发 `PUT(redacted)`；零容忍用户可配服务端 `APNS_HIDE_PREVIEW=true`） | **本机递增 `minAllowedPrivacyEpoch`（同时落盘 `privacy-gate.json` 与非同步 Keychain）并将当前实例写入 `revokedFleetInstanceIds`、清空 `allowedFleetInstanceIds`；无论未知迟到远端 `start` 还是 `unlink` 后重启再关锁，所有旧 `privacyEpoch` 实例永不重新显明** |
| `APNS_HIDE_PREVIEW=true` / 租约过期 / 策略或门禁未知 | fail-closed 匿名 | 匿名（无审批按钮；剥离 JID/sessionId/workItemId） | 强制匿名 `redacted: true` |
| 登出 / 切账号 / 紧急降级 v97 | 清空快照与门禁 | 解绑设备令牌；降级 v97 前原子删非确认明文订阅并启修补版 `APNS_HIDE_PREVIEW=true` 或停推 | 立即结束旧岛并解绑 |

   - **本机 7 项全校验实时门禁（`privacy-gate.json`，硬预算 `4 KiB = 4096 B`，满载 128 条撤销 ID 实测 2721 B）与跨端 `privacy_epoch` 单调收敛**：
     - 字段：`accountHash`、`bindingTag`（16-hex）、`privacyGeneration`、**`minAllowedPrivacyEpoch: Int`**（严格按 `(normalizedServerURL, deviceId, bindingId)` 隔离并冗余存本机非同步 Keychain，范围 `1 ... 999_999_999`；新绑定以服务端初始 `1` 初始化）、`redacted: Bool`、`allowedFleetInstanceIds: [String]`、`revokedFleetInstanceIds: [String]`（上限 128 条 FIFO 辅助纵深防御）、`leaseExpiresAtMs: Int64`（15 分钟明文租约）、`updatedAtMs`；
     - `HCFleetLocalPrivacyGateCache` 每次查询执行微秒级 `stat` 比对 `(dev, ino, mtime_nsec, size)`，单 FD 限长读上限 `4097 B`；
     - **`FleetLiveActivity` 渲染前必须同时满足全部 7 项（缺一即强制匿名）**：
       1. `contentState.redacted == false`；
       2. `gate.redacted == false`；
       3. **`nowMs >= gate.updatedAtMs && nowMs < gate.leaseExpiresAtMs`**（防墙钟回拨无限延长租约，发现回拨立即 fail-closed 匿名！）；
       4. `gate.accountHash == attributes.accountHash`；
       5. `gate.bindingTag == attributes.bindingTag`；
       6. **`attributes.privacyEpoch >= gate.minAllowedPrivacyEpoch`**；
       7. `!gate.revokedFleetInstanceIds.contains(attributes.fleetInstanceId) && gate.allowedFleetInstanceIds.contains(attributes.fleetInstanceId)`；
     - **统一明文发布准入条件（Widget 与 Live Activity 均须晚于服务端权威隐私与全局预览策略确认，含墙钟回拨与多源乱序保护！）**：
       ```swift
       let ageMs = nowMs - globalPreviewConfirmedAtMs
       let canPublishPlaintext =
           !appLockEnabled &&
           !pendingPolicySync &&
           serverStatus.reportsPreviewPolicy &&
           !latestGlobalHidePreview &&
           ageMs >= 0 && ageMs < 900_000 &&
           confirmedPolicy.privacyMode == .full &&
           confirmedPolicy.privacyEpoch >= localMinAllowedPrivacyEpoch &&
           (confirmedPolicy.fullPreviewLeaseUntilMs ?? 0) > nowMs
       ```
       - **权威全局预览新鲜度、墙钟回拨与多源乱序裁决**：`latestGlobalHidePreview` 与 `globalPreviewConfirmedAtMs` 仅由真实服务端响应（`GET /status`、`POST /device-bind`、`PUT /device-policy`、`POST /device-presence` 或 WS `fleet_snapshot`）刷新；客户端维护会话级单调 `globalPrivacyRequestEpoch: UInt64`——每当任一通道观察到 `globalHidePreview == true` 收紧时立即递增 `globalPrivacyRequestEpoch += 1` 使此前全部在途请求失效，任何 `startedEpoch < currentGlobalPrivacyRequestEpoch` 迟到的旧 `false` 响应一律丢弃（放松授权必须来自收紧之后新发起的有效确认！）；`ageMs` 强制 `0 <= ageMs < 900_000` 防墙钟回拨；**严禁凭超过 15 分钟未刷新的过期 `global_hide_preview == false` 反复续签本机明文租约**——每次门禁续期前必须先获服务端重新确认，且 `leaseExpiresAtMs` 严格钳制为 `min(globalPreviewConfirmedAtMs + 900_000, confirmedPolicy.fullPreviewLeaseUntilMs!)`；未能取得可信预览策略时始终保持匿名；
       - **离线关闭 App Lock 时**：允许本机主 App 界面正常解锁使用，但因 `!canPublishPlaintext`，**App Group 快照与 `privacy-gate.json` 严格保持匿名**（绝不先发明文快照或 `redacted: false` 门禁！）；
       - **本地 `minAllowedPrivacyEpoch` 上界保护**：每次递增发现即将超过 `999_999_999` 时，由当前活跃认证世代主动递增 `binding_epoch += 1` 发起受控 `POST /device-bind` 重置为新绑定 `privacy_epoch = 1`（而非提交 `1000000000` 触发 `400`）；
       - **跨端单调收敛**：本机每次推高 `minAllowedPrivacyEpoch`（离线/在线开锁、关锁、或门禁丢失/损坏/`unlink` 后重建）时，无论 `privacy_mode` 最终是否变化，均标记 `pendingPolicySync = true` 并递增 `policyRevision`，通过 `PUT /device-policy(minimum_privacy_epoch: localFloor)` 请求服务端推进 `privacy_epoch`；在满足全部 `canPublishPlaintext` 之前，Widget 与新岛均保持匿名（**严禁**通过降低本机下界解决失步！）。
     - **收紧/放松严格写入顺序（先使扩展失效再持久化 Keychain，明文发布严格置于确认之后）**：
       - **收紧隐私 / 登出**：① **最先使扩展可见的旧授权立即失效**：写 `privacy-gate.json(redacted: true, minAllowedPrivacyEpoch: nextFloor, allowedFleetInstanceIds: [], revokedFleetInstanceIds: union(old, allKnownAndEnumerated))`（若写盘失败如 `ENOSPC`/I/O，立即依次 `unlink` 删除 `privacy-gate.json`、`system-snapshot.json`、`fleet-avatar-look.*.json`）；② 随后持久化更新本绑定 Keychain `minAllowedPrivacyEpoch = nextFloor`（若 ①→② 之间进程崩溃，下次主 App 冷启动检测到 `privacy-gate.json` 已 `redacted` 或缺失，自动把 Keychain 下界拉齐至 `max(keychain, gate, server) + 1` 并触发收敛 PUT）；③ 写匿名 `system-snapshot.json`；④ `.immediate` 结束旧明文 Live Activity；⑤ `WidgetCenter.shared.reloadAllTimelines()`；
       - **放松隐私（关闭 App Lock）**：① 递增本绑定 Keychain `minAllowedPrivacyEpoch = max(keychain, serverPrivacyEpoch) + 1`（超上限则先受控重绑）并标记 `pendingPolicySync = true`，保持 App Group 匿名直至联网完成 `PUT /device-policy(privacy_mode: 'full', minimum_privacy_epoch: nextFloor)` 且 **`canPublishPlaintext == true`**；② 确认通过后先写新明文 `system-snapshot.json`（递增 `privacyGeneration`）；③ 再写 `privacy-gate.json(redacted: false, minAllowedPrivacyEpoch: nextFloor, allowedFleetInstanceIds: [], revokedFleetInstanceIds: retainedRevoked, leaseExpiresAtMs: min(globalPreviewConfirmedAtMs + 900_000, confirmedPolicy.fullPreviewLeaseUntilMs!))`（**门禁租约严格以最新服务端确认时间起算且不超过服务端明文租约上限；初始白名单严格为空 `[]`，绝不从 `Activity.activities` 枚举回填！**）；④ **Live Activity 正向准入规则**：仅当 `canPublishPlaintext == true` 且随后由本机 `/claim` 或服务端 `/snapshot`·`/update-token` 确认 `created_privacy_epoch >= nextFloor` 且 `!redacted` 且不在 `revokedFleetInstanceIds` 中的新实例，才加入 `allowedFleetInstanceIds`；⑤ `reloadAllTimelines()`；
     - **诚实平台边界声明**：① `WidgetCenter.shared.reloadAllTimelines()` 属异步尽力通知；② `leaseExpiresAtMs` 保证下一次门禁/时间线/视图求值时立即发现过期并切匿名，WidgetKit 系统已缓存的旧截图是否在第 15 分钟整毫秒从桌面消失仍受系统刷新调度约束；③ 若系统级只读介质导致写盘与 `unlink` 均失败，或在写门禁文件之前进程被系统瞬间强杀，跨进程即时撤销无法保证（依赖租约到期 + 下次启动收敛 + 主进程告警）；④ 离线期间系统已投递展示的远端通知无法远程撤回。
   - **脱敏白名单**：`redacted: true` 时 Live Activity 仅输出四计数、`v`/`rev`/`eventTs`/`redacted: true` 与最多 2 条匿名项（`id: "r:0"`/`"r:1"`、`kind`、通用 `title`、空 `place`/`detail`/`workflowPhase`、`deepLink: "happyclaw://pending"`）；普通通知剥离 `workspaceJid`/`sessionId`/`workItemId`/`workflowTaskId`，`aps.thread-id = "hc-redacted"` 且省略 `aps.category`。

---

## 3. 模块 2 — Apple 端统一 Fleet 灵动岛回归与升级

### 3.1 跨目标共享目录与 Target Membership 冻结

> **macOS SDK 边界**：Xcode 27.2 macOS SDK 可 `import ActivityKit`，但 `ActivityAttributes` 标有 `@available(macOS, unavailable)`。共享扩展源码统一放在 **`Apps/iOS/Shared/`**，绝不放入被 `HappyClawMac` 编译的 `Apps/Shared/`。

| 共享文件路径 | 编译入的 Targets | 排除的 Targets | 允许 Import 白名单 |
| --- | --- | --- | --- |
| `Apps/iOS/Shared/HappyClawActivityAttributes.swift` | `HappyClaw`、`HappyClawWidgets` | `HappyClawMac`、`HappyClawShare` | `Foundation`, `ActivityKit`, `HappyClawCore` |
| `Apps/iOS/Shared/HappyClawControlIntents.swift` | `HappyClaw`、`HappyClawWidgets` | `HappyClawMac`、`HappyClawShare` | `Foundation`, `AppIntents`, `HappyClawCore`, `HappyClawKit` |

```swift
import ActivityKit
import Foundation
import HappyClawCore

public nonisolated struct HCFleetActivityAttributes: ActivityAttributes, Sendable, Hashable {
    public typealias ContentState = HCFleetState

    public var accountHash: String       // 16-hex AccountIdentityKey(serverURL, userId).directoryName
    public var bindingTag: String        // 16-hex sha256(binding_id)[0..<8]，防止 A→B→A 跨绑定残留展示
    public var fleetInstanceId: String   // 16-hex 服务端/前台申领的实例 ID
    public var privacyEpoch: Int         // 实例签发时的不可伪造隐私世代（必须 >= gate.minAllowedPrivacyEpoch）
    public var startAttemptId: String    // 12-hex（本地前台启动保留 "000000000000"，远端随机非零 12-hex）

    public init(accountHash: String, bindingTag: String, fleetInstanceId: String, privacyEpoch: Int, startAttemptId: String = "000000000000") {
        self.accountHash = accountHash
        self.bindingTag = bindingTag
        self.fleetInstanceId = fleetInstanceId
        self.privacyEpoch = privacyEpoch
        self.startAttemptId = startAttemptId
    }
}
```

- **轻量化扩展进程缓存落点**：`HCFleetAvatarLookCache` 与 `HCFleetLocalPrivacyGateCache` 位于 **`Packages/HappyClawKit/Sources/HappyClawKit/WidgetExtensionCaches.swift`**，复用 `HappyClawKit` 既有 `import os`（`OSAllocatedUnfairLock`）白名单，不放宽 Widgets 白名单；主 App 侧由 Track A3 同步维护 `fleet-avatar-look.<accountHash>.json`（≤ 4 KiB 限长读）与 `privacy-gate.json`，登出即清。

### 3.2 `HappyClawCore` 纯状态机与 `HappyClawKit` Wire DTO 分层（严格单向依赖）

遵循 **`HappyClawSession → HappyClawCore → HappyClawKit`**（零 Kit 反向引用 Core）：

| 包与文件路径 | 预估行数 | 职责边界 |
| --- | --- | --- |
| `HappyClawKit/.../LiveActivityPushAPI.swift` + `FleetWebSocketFrame.swift` + `DeviceBoundEventTransport.swift` | ~340 + ~120 + ~100 行 | 纯 Wire DTO（`HCFleetWireState` 等）、REST 端点、按服务域隔离的 Keychain 安装身份与按 `(serverURL, bindingId, token)` 作用域保存的普通 APNs `registration_id`、`DeviceBoundEventTransport` WS 握手 Header 装饰器 |
| `HappyClawKit/.../WidgetExtensionCaches.swift` | ~150 行 | `HCFleetAvatarLookCache`、`HCFleetLocalPrivacyGateCache`（`OSAllocatedUnfairLock` + 每次查询轻量 `stat` 感知跨进程变更 + 同 FD 限长读） |
| `HappyClawCore/.../HCFleetActivityModels.swift` | ~280 行 | `HCFleetPhase`、`HCFleetItemKind`（含 `.blocked` 与 `.unknown`）、`HCFleetProgress`、`HCFleetAvatarLook`、`HCFleetItem`、`HCFleetState` + `init(wire:)`、`HCIslandCell`、`HCIslandGlyphLook`、`HCFleetText` |
| `HappyClawCore/.../HCFleetSnapshotBuilder.swift` | ~240 行 | `HCFleetSourceItem`、安全去重、优先级排序、严格脱敏投影（遵循 §2.5 白名单） |
| `HappyClawCore/.../HCFleetPayloadBudget.swift` | ~180 行 | `maxEncodedPayloadBytes = 3_072`、`[.withoutEscapingSlashes, .sortedKeys]` 编码校验、字素簇截断、5 阶段裁剪 + 本地 `<= 3584 B` 校验 |
| `HappyClawCore/.../HCFleetLifecyclePlanner.swift` | ~220 行 | `HCFleetActivityLifecycleState`、`HCFleetExistingActivity`、`HCFleetLifecycleAction`、`HCFleetReconcilePlan`、单源 `(fleetInstanceId, rev, eventTs)` 单调防回跳、重复岛收口、瞬断保留 |

### 3.3 `LiveActivityCoordinator` 架构落点、Swift 6 隔离执行与五态生命周期

1. **Stage 0 前置抽象挂载与五态会话激活协议（明确区分冷恢复复用 vs 重绑）**：
   - Stage 0（Track A0）在 `LiveActivityHook.swift` 定义 `AccountSessionLiveActivityHook`、`AccountSessionDevicePolicyHook`、`HCLiveActivityDiagnosticSnapshot`，并在 `AccountSession.swift` 声明这两个 `@ObservationIgnored public var` 可选挂载点；`LiveActivitySettingsSection.swift` 仅依赖该协议与 `PreferencesStore.liveActivitiesEnabled`（默认 `true`），零主 App 反向依赖。
   - **五态激活生命周期（`created → authenticated → bound → policyApplied → registered`）**：`AppEnvironment` 在真实认证就绪入口（冷恢复 `.live` 与交互登录 `commitAuthenticatedSession`；服务端 `src/routes/auth.ts:1027, 1065–1087` 改密换签在客户端体现为原会话复用或失效后重新认证）触发 `APNsDevicePolicyCoordinator.activateIfAuthenticated()`：
     1. 探测 `GET /api/push/apns/status`：仅当明确 HTTP 200 且 `device_bind_supported != true` 时将 `HappyClawAPIClient.apnsRegistrationMode` 切至 `.legacyConfirmed` 并**立即执行单飞冲刷 `pendingOrdinaryAPNsToken`** 结束新版绑定流程；网络错误/5xx 保持 `.unresolved` 等待后续重试，绝不降级；
     2. **按 §2.3 绑定复用表调用 `POST /device-bind`**：同一 `(normalizedServerURL, userId)` 的常规冷恢复**复用 Keychain 既有 `binding_epoch` 与 `binding_id`**（仅当首次建绑、交互式重新登录、切账号或服务端返 `409 rebind_required` 时才由当前活跃认证世代递增 `binding_epoch += 1` 受控重绑，绝不抹掉冷启前已发出的远端 `start_pending` 或现存灵动岛！）；
     3. **基于 9 字段 `ConfirmedDevicePolicy` 的策略补发（杜绝 bind 成功丢响应或单字段失配跳过同步）**：只要满足 **`policy.policy_revision == 0` || Keychain 从未记录 `confirmedPolicySummary` || `pendingPolicySync == true` || 本机期望策略与服务端返回的完整 9 字段 `policy` 任意字段不一致 || `policy.privacy_epoch < localMinAllowedPrivacyEpoch` || 明文租约临期** 任一条件，立即提交 `PUT /device-policy(minimum_privacy_epoch: localMinAllowedPrivacyEpoch)`，直至收到一致确认且 `policy.privacy_epoch >= localMinAllowedPrivacyEpoch` 后更新 `confirmedPolicySummary` 进入 `policyApplied`；
     4. 安装会话固定世代的 `DeviceBoundEventTransport` 快照与 `HappyClawAPIClient.apnsRegistrationMode = .bound(identity)`（若 WS 已先连则平滑重连完成设备绑定），**单飞冲刷** `pendingOrdinaryAPNsToken`；
     5. 启动 `LiveActivityCoordinator` 执行精确对账。
2. **Swift 6 严隔离执行器（跨隔离域仅传 `activityID`）+ 显式 `timestamp:` 重载**：
   - 严禁 `@unchecked Sendable` 包装 `Activity<HCFleetActivityAttributes>`，亦**严禁**将非 `Sendable` 的 `Activity` 引用跨 actor 传递；
   - `actor HCActivityKitExecutor` 对外只接收 `activityID: String` 与纯 `Sendable` 状态/命令；在执行域内每次经 `Activity<HCFleetActivityAttributes>.activities.first(where: { $0.id == activityID })` 重新解析目标活动并执行串行队列（`inFlight` + `pendingUpdate` 合并最新 `(rev, eventTs)` + `pendingEnd` 终态屏障）与 FIFO `endedActivityRing`（上限 256，跨重启由服务端 15m 墓碑保障）；
   - **强制使用 ActivityKit 显式 `timestamp:` 重载**：
     ```swift
     await activity.update(content, timestamp: Date(timeIntervalSince1970: TimeInterval(state.eventTs)))
     await activity.end(content, dismissalPolicy: policy, timestamp: Date(timeIntervalSince1970: TimeInterval(state.eventTs)))
     ```
   - **前台本地起岛与失败回滚**：先调 `POST /claim` 取得 `(fleet_instance_id, binding_tag, privacy_epoch, start_attempt_id="000000000000", rev=1, event_ts, row_version, content_state)`，传入 `HCFleetActivityAttributes(accountHash:, bindingTag:, fleetInstanceId:, privacyEpoch:, startAttemptId: "000000000000")` 调用 `Activity.request(..., pushType: .token)`；若 `Activity.request` 抛错立即调用 `DELETE /live-activity/token(scope='activity', reason='claim_aborted', fleet_instance_id:, start_attempt_id:, expected_row_version:)` 回退服务端至 `idle`。每次 `await` 返回后复核 `accountHash`、`bindingTag`、`fleetInstanceId`、`generation` 与终态。
3. **冷启动全量监听、严格先 `/snapshot` 后枚举对账与完整 Teardown**：
   - 启动早期安装 `pushToStartTokenUpdates` 与 `activityUpdates`，枚举既有 `pushToStartToken` 与 `activities` 挂载监听并主动补报非空 `activity.pushToken`；
   - **严格对账顺序（消除旧存活集配新服务端边界）**：① 先调 `GET /snapshot` 获取 `(observed_row_version, observed_binding_token_revision)`；② **随后**重新枚举本机 `Activity.activities` 构造 `active_activities`；③ 提交 `POST /reconcile`（若服务端返回 `409 reconcile_retry_required` 则重复 ①→③ 最多 3 次）。
   - **彻底修复 `AccountSession+Teardown.swift`**：删除 L164 全局 `APNsPushCenter.shared.deviceTokenHex` 回退；将 `HappyClawAPIClient.apnsRegistrationMode` 切为 `.revoked`；同步捕获当前会话专属 `(apiClient, accountHash, bindingId, deviceId, deviceSecret, ordinaryRegistrationId, inFlightRegisterTask, inFlightPendingFlushTask)`，等待在途注册与 pending 冲刷任务均返回最终 `(token, registrationId)` 后发起版本化注销（防止冲刷期间切账号遗漏注销，净减少 `AccountSession+Teardown.swift` 行数，逻辑拆至 `AccountSession+APNsTeardown.swift`）。

### 3.4 Persona 风格灵动岛 UI（`Apps/Widgets/Sources/`，单文件 < 800 行）

拆分为 4 个独立文件（零硬编码动画、零重复动画、零 `#if os(`、零 `Date.>=/<=`，不链接 `HappyClawDesignSystem`）：

| 文件路径（`Apps/Widgets/Sources/`） | 预估行数 | 视觉与交互规范 |
| --- | --- | --- |
| `FleetDesignTokens.swift` | ~180 行 | 高对比语义色板（`needsYou` / `working` / `done` / `failed`）、实测几何尺寸 `HCIslandMetrics`；固定字号标注 `// hc-allow-fixed-font: Dynamic Island fixed geometry`（受规则 11 显式守卫） |
| `FleetAvatarFace.swift` | ~280 行 | 纯矢量静态圆形 HappyClaw 头像（零位图内存开销，外环色随 `HCFleetPhase`/`isStale` 切换） |
| `FleetIslandPrimitives.swift` | ~260 行 | `HCIslandWidth`（`#if compiler(>=6.4)` + 顶层 `@available(iOS 27.0, *) HCIslandWidthIOS27`）、`HCIslandNumber`、`HCIslandPair`、`HCIslandRing`、`HCIslandLeading`、`HCIslandTrailing`、`HCIslandMinimal`、`HCFleetProgressBar` |
| `FleetLiveActivity.swift` | ~290 行 | `HappyClawFleetLiveActivity: Widget`（`ActivityConfiguration(for: HCFleetActivityAttributes.self)` + `.supplementalActivityFamilies([.small])`）：渲染前首先经 `HCFleetLocalPrivacyGateCache` 共享校验方法核验完整 7 项（`contentState.redacted == false` + `gate.redacted == false` + `nowMs >= gate.updatedAtMs && nowMs < leaseExpiresAtMs` + `accountHash` + `bindingTag` + `attributes.privacyEpoch >= gate.minAllowedPrivacyEpoch` + `!revoked && allowed`，任一失败或 `v > 2` 强制匿名）；紧凑态支持限宽单字形（真机 iOS 27 必测）；展开态展示 26pt 头像 + 计数 + 最多 2 条可点击任务行（含 Workflow 阶段/静态进度条、`Text(timerInterval:)`）；锁屏态 `.dynamicTypeSize(...DynamicTypeSize.large)` + ~160pt 设计预算自适应 2–3 行 + `.stale` 态 + `.activityBackgroundTint(.black)` |

---

## 4. 模块 3 — 桌面 / 锁屏 / 控制中心小组件彻底重构与接入

### 4.1 语义投影、显式刷新结果驱动的双域新鲜度与完整门禁

1. **三类元数据严格解耦（零改冻结 `AppStore`）**：
   - **`HCSystemSnapshotContent: Codable, Equatable, Sendable`**（不含任何时间戳，作为 `HappyClawRootView.swift` `.task(id: SystemIntegrationCoordinator.systemSnapshotContent(for: store))` 稳定防抖键）：
     - `accountHash: String?`、`bindingTag: String?`、`privacyGeneration: Int`、`connectionStatus: ConnectionStatus`（`connected` \| `connecting` \| `signedOut` \| `unknown`）、`running: Int`、`pending: Int`、`recent: [RecentSession]`（≤5）、`workspaces: [WorkspaceSummary]`（≤24，带跨绑定失效的账号+绑定作用域键 **`entityKey = "w:<acc8>:<bind8>:<sha256-12(jid)>"`**，锁态绝不写入真实工作区名）、`pendingItems: [PendingItemSummary]`（≤8）、`activeTasks: [ActiveTaskSummary]`（≤8）、`redactionState: RedactionState`（`none` \| `locked` \| `privacyPolicy`，未知值 fail-closed 回退 `.locked`）。
   - **显式刷新结果驱动双域新鲜度（绕过既有 `Void` 封装，零改 `AppStore*.swift`）**：
     - 在 `Packages/HappyClawCore/Sources/HappyClawCore/StateCache.swift` 为 `HCCoalescedRefresh` 新增带结果的变体 `enum HCRefreshOutcome: Sendable { case fetchedFresh, coalescedFresh, reusedCache, partialFailure, failed, cancelled }`（确保合并请求的等待者拿到同一真实结果）；
     - `AppResumeController.swift:281–327, 380–522` **不再**通过返回 `Void` 的 `AppStore+Workflows.swift:37–39` `store.refreshInbox(...)` 调用，改为直接调用返回 `HCRefreshOutcome` 的 `InboxWorkflowCoordinator.refreshInboxWithOutcome(..., store: store)`，并将 `State/InboxQuestionsSync.swift:82–108` 与内部任务组改为结构化结果收集（不吞部分网络错误）；
     - `HCSystemSnapshot` 分别记录 `statusUpdatedAt: Date?` 与 `activityUpdatedAt: Date?`（兼容保留 `updatedAt: Date` 取最新有效刷新时间），多域聚合严格分离：仅当对应域取得 `.fetchedFresh` / `.coalescedFresh` 时推进各自新鲜度（inbox 部分失败不推进 `statusUpdatedAt`，只更新 activity 时不延长 `statusUpdatedAt`，取消与 `.reusedCache` 绝不伪造刷新）；`persistedAt: Date?` 仅记写盘时间，App Lock 脱敏重写只推进 `persistedAt` 与 `privacyGeneration`；真实同步成功且距上次落盘满 10 分钟时显式调用 `SystemIntegrationCoordinator.refreshSnapshotFreshness(...)` 重置 `staleAt`。
2. **保留 `read() throws` + 新增 `readForDisplay()` + 单 FD 循环限长读**：
   - 保留 `public func read() throws -> HCSystemSnapshot`，新增 `public func readForDisplay() -> HCSystemSnapshot? { try? read() }`；
   - `read()` 打开同一 `FileHandle` 循环调用 `read(upToCount:)` 处理短读，直至 EOF 或累计达 `65_537` 字节（超 `65_536 B` 立即抛 `SnapshotReadError.fileTooLarge`）。
3. **完整三元组 + 租约门禁、视图渲染期二次复核与防脏写**：
   - `privacy-gate.json` 与 `system-snapshot.json` 均携带 `(accountHash, bindingTag, privacyGeneration)`，门禁另含 `leaseExpiresAtMs`；
   - Widget Provider **与** SwiftUI Widget `View.body` 渲染期以及 `EntityQuery` 均复用 `HCFleetLocalPrivacyGateCache` 提供的共享时间与门禁校验方法，强制核验全部五项：① `privacy-gate.json` 存在可读且 `gate.redacted == false`；② **`nowMs >= gate.updatedAtMs && nowMs < gate.leaseExpiresAtMs`**（与 §2.5 一致，防墙钟回拨）；③ `snapshot.accountHash == gate.accountHash`；④ `snapshot.bindingTag == gate.bindingTag`；⑤ `snapshot.privacyGeneration == gate.privacyGeneration` 且 `snapshot.redactionState == .none`——任一不满足（含旧 v1 快照）一律 fail-closed 展示匿名或空态；
   - `SystemIntegrationCoordinator` 在最终原子写入（`.atomic` + `.completeFileProtectionUntilFirstUserAuthentication`）前复核 `writeGeneration`，并严格遵循 §2.5 收紧写序与写失败 `unlink` 兜底。
4. **差异化字段裁剪**：展示文本 ≤ 64 UTF-8 字节字素簇截断；标识符绝不截断（超 256 B 直接丢弃条目）；深链绝不截半（超 256 B 回退 `happyclaw://pending`）；整份快照 JSON 严格 `<= 32,768 B`。

### 4.2 小组件矩阵与 ControlWidget 跨进程解耦（`Apps/Widgets/Sources/`）

共享支撑文件 `Apps/Widgets/Sources/HCWidgetTimelineSupport.swift` 统一负责快照+门禁完整五项校验、有序多 Entry 时间线构建（全用 `.timeIntervalSinceReferenceDate` 比较，零 `Date.>=/<=`）与 Smart Stack `TimelineEntryRelevance` 评分：

1. **`HappyClawStatusWidget`（升级既有 `kind: "HappyClawStatus"`，消除 `workspace == nil` 歧义）**：
   - 支持 `.systemSmall` / `.systemMedium` / `.systemLarge` / `.accessoryInline` / `.accessoryCircular` / `.accessoryRectangular`；
   - 升级为 `AppIntentConfiguration(kind: "HappyClawStatus", intent: HCStatusWidgetIntent.self, provider: ...)`，采用非可选哨兵实体 `@Parameter(title: "工作区", default: HCWorkspaceEntity.all) var workspace: HCWorkspaceEntity`（`.all` 固定 `id == "__all__"`）与 `@Parameter(title: "显示最近会话", default: true) var showRecentSessions: Bool`；
   - `suggestedEntities()` 门禁锁定/过期/未登录仅返回 `[.all]`；`entities(for:)` / `entities(matching:)` 仅在门禁有效时匹配当前 `(accountHash, bindingTag)` 作用域的 `w:<acc8>:<bind8>:...` 实体（A→B→A 或同账号重登后旧配置自动失效并提示长按重选，绝不持久化或暴露敏感工作区名）；
   - Smart Stack `TimelineEntryRelevance`：`pending > 0` → `90`；`running > 0` → `60`；`isStale` 或空闲 → `10` / `0`。
2. **`HappyClawActivityWidget`（新增 `kind: "HappyClawActivity"`）**：
   - 支持 `.systemSmall` / `.systemMedium` / `.systemLarge` + 同款 `HCWorkspaceEntity` 非可选 `.all` 默认实体；展示 `snapshot.activeTasks`（使用独立的 `activityUpdatedAt` 新鲜度计算 `staleAt`），点击 `Link(destination:)` 直达会话或工作项。
3. **`ControlWidget` 3 文件解耦与跨进程执行保证**：
   - **`Apps/iOS/Shared/HappyClawControlIntents.swift`**（`HappyClaw` + `HappyClawWidgets`，仅 import `Foundation`/`AppIntents`/`HappyClawCore`/`HappyClawKit`）：定义 `HCOpenNewChatIntent`、`HCOpenVoiceAskIntent`、`HCOpenPendingInboxIntent`（`supportedModes = .foreground(.immediate)`），经 `@MainActor` `HCControlIntentBridge.dispatch(route:trigger:)` 转发，未注册抛 `HCControlIntentError.hostAppDispatcherUnavailable`；
   - **`Apps/Widgets/Sources/HappyClawControls.swift`**（仅 `HappyClawWidgets`）：定义 `HCNewChatControl`、`HCVoiceAskControl`、`HCPendingInboxControl` 三个顶层 `ControlWidget`；
   - **`Apps/Shared/HappyClawIntents.swift`**（`HappyClaw` + `HappyClawMac`）：保留既有 App Shortcuts 与 `HappyClawIntentRouter`。
   - **可信语音触发链路（两条延迟消费链全打通）**：`HCSystemRouteTrigger(source: .externalURL | .trustedAppIntent, expiresAt:, sessionUUID: UUID?)` 贯通 `HCControlIntentBridge → HappyClawIntentRouter → AppEnvironment+Routing → SceneRegistry` 及 **`AppEnvironment.swift:243–288`（`updateScenePhase` 延迟执行链）与 `AppEnvironment.swift:618–643`（`consumePendingRouteIfReady` 延迟消费链）** → `SceneSession+Actions`；外链或过期触发绝不自动开麦。
   - **`Apps/Widgets/Sources/HappyClawWidgets.swift`**：单一 `@main struct HappyClawWidgetBundle: WidgetBundle` 包含 6 个组件；扩展仅链接 `HappyClawCore` + `HappyClawKit`，以真机 Release Instruments 6 组件+灵动岛并发峰值内存 ≤ 30 MB 作为项目验收硬上限。

### 4.3 刷新闭环、显式注册协议状态机、会话世代 Transport 隔离、隐私 REST 矩阵与 macOS APNs

1. **按 `kind` 精准刷新**：`statusHash` 与 `activityHash` 均纳入 `accountHash`、`bindingTag`、`privacyGeneration` 与各自独立新鲜度的 `staleAtBucket`（10 分钟分桶）。
2. **iOS 后台静默刷新（单入口 async delegate 签名）**：
   - 在 `Apps/iOS/Sources/HappyClawApp.swift` 仅实现单一 `func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult`；
   - delegate 域内立即解析纯 `Sendable` `HCSilentPushSignal(kind, accountHash, syncRev)`；复用 `AppEnvironment.swift:307–329` Keychain 可读性语义；≤ 20s 后台 Deadline（写盘前复核 `AccountSession.id` 未切换）；**仅拉取与写盘成功后才持久化提交 `syncRev`**。
3. **显式 `APNsRegistrationMode` 阻塞旧注册链 + 会话固定世代 WS/HTTP Transport 隔离（零改 `AppStore*.swift`）**：
   - **`HappyClawAPIClient.swift` 显式注册协议状态机**：Track A1 从 `HappyClawAPIClient.swift` 成组迁出 Cookie 解析静态辅助（L1217/L1270–1330 附近）至 `HappyClawAPIClient+StaticHelpers.swift`（净行数 ≤ 1360 < 1375 基线）；在 `actor HappyClawAPIClient` 本体声明：
     ```swift
     public enum APNsRegistrationMode: Sendable {
         case unresolved
         case legacyConfirmed
         case bound(APNsDeviceIdentity)
         case revoked
     }
     private var apnsRegistrationMode: APNsRegistrationMode = .unresolved
     private var pendingOrdinaryAPNsToken: String?
     public func setAPNsRegistrationMode(_ mode: APNsRegistrationMode) { apnsRegistrationMode = mode }
     func currentAPNsRegistrationMode() -> APNsRegistrationMode { apnsRegistrationMode }
     ```
     当冻结的 `AppStore.syncAPNsTokenToServer` / `AppStore+WorkspacesAndChat.swift:131–134` 早于协调器触发 `registerAPNsDeviceToken` 时：
     - **`.unresolved` 严格非阻塞**：仅合并保存最新 `pendingOrdinaryAPNsToken` 并**立即返回待重试结果**（绝不挂起等待协调器，彻底消除 `restoreSavedSessionNow → markLive → bootstrapConnectedState → refreshWorkspaces → syncAPNsTokenToServer` 启动等待环，亦严禁发出旧版无 `binding_id` 请求！）；
     - 协调器切换至 **`.legacyConfirmed`** 或 **`.bound(identity)`** 均触发单飞冲刷 `pendingOrdinaryAPNsToken`；
     - **`.revoked`** 清空 `pendingOrdinaryAPNsToken` 并拒绝发送。`PasskeyAndPush.swift` 净增量 ≤ 8 行（总 ≤ 793 < 800）。
     - **既有单元测试显式构造模式**：Track A1/A3 分别更新 `PasskeyAndPushTests.swift`、`ReviewFixTests.swift` 与 `AuditRegressionTests.swift` 显式设置测试注册模式（不靠给测试默认开 legacy 绕过门禁），并保留独立的 `.unresolved` 零网络请求断言。
   - **每会话固定 `sessionGeneration` 的 WS/HTTP 装饰器与跨源重定向拦截**：
     - 每个 `AccountSession` 持有绑定自身不可变 `expectedSessionGeneration: UInt64` 的 `DeviceBoundEventTransport(base:, provider:, expectedSessionGeneration:)`（实现真实 `EventTransport.connect(request:) -> any EventTransportConnection`）：同步比对 `expectedSessionGeneration == provider.currentGeneration` 与归一化 `https↔wss` / `http↔ws` / 端口 / `basePath`，彻底阻断同域 A→B 切换时旧 A 连接蹭取新 B 绑定快照；
     - 实际重定向控制落在 `URLSessionTaskDelegate`（WS 经 `URLSessionWebSocketTransport` 注入任务 delegate、HTTP 经 `HappyClawAPIClient+StaticHelpers.swift` / `Transports.swift` 的 `DeviceSecretRedirectDelegate` 注入 `URLSessionHTTPTransport`）：**凡携带 `X-HC-Device-Secret` Header 或设备密钥请求体的请求遇到任何跨源 HTTP 重定向（含 301/302/303/307/308 防请求体重放），直接拒绝重定向（返回 `nil` 或取消任务并报错）**，绝不透传凭据。
4. **App Lock 与设备策略 REST 明确行为矩阵**：

| 触发场景 | 允许的策略 / 同步 REST | 对应测试契约 |
| --- | --- | --- |
| 首次登录 / 切账号 / 受控重绑 | 1 次 `POST /device-bind` + 1 次初始 `PUT /device-policy` | 设备绑定与初始策略单测 |
| 同一已恢复绑定的常规冷启动 | `POST /device-bind` 幂等复用（不删 LA 状态）；仅在 `policy_revision == 0`、无确认记录、`pendingPolicySync`、9 字段 `ConfirmedDevicePolicy` 任意失配、`privacy_epoch < localFloor` 或租约临期时补发 `PUT /device-policy` | 冷恢复接管与策略收敛单测 |
| **活跃会话正常落锁 / 解锁 / 修改锁屏延迟** | **严格 0 次 REST、0 次 resync** | 保留 `Stage1IntegrationTests.swift:257–264`；`AppLockSecurityTests.swift:381–454` 拆分为「落锁/解锁/改延迟 0 REST」与「主动切换 App Lock 开关最多 1 次策略 PUT」 |
| 用户在设置中主动开启或关闭 App Lock | 每次有效策略变化最多 1 次 `PUT /device-policy`（离线失败标记 `pendingPolicySync` 并立即停止在 presence 传 `renew_full_preview: true`） | 策略同步与租约到期单测 |
| 前台 60s 设备 presence 心跳 | 仅续在场 TTL（仅在未开 App Lock 且 `!pendingPolicySync` 时显式传 `renew_full_preview: true` + `expected_policy_revision`），绝不被锁态事件直接触发 | Presence 独立单测 |

5. **macOS APNs 独立能力链路（严格区分 macOS 专属 Entitlement 键）**：
   - 独立开关 **`HAPPYCLAW_MAC_APNS`**（默认 `NO`），`macos` 与 `mac-testflight` 均显式写入 `HAPPYCLAW_MAC_APNS_ENABLED = YES | NO` 至 `Apps/macOS/Info.plist`；
   - 无签名 `macos` job 固定 `HAPPYCLAW_MAC_APNS=NO` 并反向断言产物不含 `com.apple.developer.aps-environment`；
   - 签名 `mac-testflight` job 显式运行 `ruby ci/ensure_apple_capabilities.rb --platform macos`，启用 `HAPPYCLAW_MAC_APNS=YES` 对齐 `CODE_SIGN_ENTITLEMENTS`；因 `mac-testflight` 导出物为 `.pkg`，Post-Export 通过 `pkgutil --expand-full` 解包后检查 `.app/Contents/Info.plist`、`embedded.provisionprofile` 与 `codesign -d --entitlements -`（核验 Bundle ID、**macOS 专属键 `com.apple.developer.aps-environment = production`**、App Sandbox 与网络权限；关闭时反向断言该键不存在）；首轮绿灯后移除 `continue-on-error: true`。源码在 `Apps/macOS/Sources/HappyClawMacApp.swift`（既有 `#if os(macOS)` 内）新增 `HappyClawMacAppDelegate`，`APNsPushCenter.swift` 补齐 `AppKit` 分支。

---

## 5. 模块 4 — 工程生成、守卫对齐与 TestFlight 发布签名打通

### 5.1 工程生成与机器守卫完整变更清单

| 文件 | 具体变更 |
| --- | --- |
| `project.yml` | `HappyClaw` `sources` 增加 `Apps/iOS/Shared`（`HappyClawMac` 排除）；`HappyClawMac` 支持按 `HAPPYCLAW_MAC_APNS` 切换 entitlements（使用 `com.apple.developer.aps-environment`） |
| `Apps/iOS/system-extensions.yml` | `HappyClaw` 增加 `HAPPYCLAW_LIVE_ACTIVITIES_ENABLED: YES`，独占 App Group 与 Keychain Groups 数组；`HappyClawWidgets` `sources` 为 `../Widgets/Sources` + `../iOS/Shared`，`dependencies` 严格保持 `HappyClawKit` + `HappyClawCore`（不含 Keychain Group，与主 App / Share 区分） |
| `Apps/iOS/Info.plist` & `Apps/macOS/Info.plist` | iOS 的 `NSSupportsLiveActivities` 与 `NSSupportsLiveActivitiesFrequentUpdates` 均绑定至 `$(HAPPYCLAW_LIVE_ACTIVITIES_ENABLED)`（当 `ext=NO` 时随工程生成一并关闭为 `NO`/`false`，杜绝回滚态残存系统 Live Activity 声明！），新增 `UIBackgroundModes: [remote-notification]` 与 `HappyClawLiveActivitiesEnabled`；macOS 新增 `HappyClawAPNsEnabled = $(HAPPYCLAW_MAC_APNS_ENABLED)` |
| `ci/generate_project.rb` & `.gitignore` | `ci/generate_project.rb` 写入 `HAPPYCLAW_LIVE_ACTIVITIES_ENABLED`（`ext=NO` 时强制 `NO`）、`HAPPYCLAW_TIME_SENSITIVE`、`HAPPYCLAW_MAC_APNS`（合成 `Apps/macOS/HappyClawMac.generated.entitlements` 写 `com.apple.developer.aps-environment` + 同步写入 `HAPPYCLAW_MAC_APNS_ENABLED`），`ephemeral_out` 覆盖全部合成 entitlements；`.gitignore` 补充忽略 `Apps/macOS/HappyClawMac.generated.entitlements` |
| `ci/check_architecture_guards.sh` | L703 `Widgets` 白名单更新为 `Foundation\|SwiftUI\|WidgetKit\|ActivityKit\|AppIntents\|HappyClawKit\|HappyClawCore`；新增 `Apps/iOS/Shared` 白名单 `Foundation\|ActivityKit\|AppIntents\|HappyClawKit\|HappyClawCore` 与写门面禁止；显式约束 `Apps/Widgets`、`Apps/Shared`、`Apps/iOS/Shared` 维持 `if_os = 0` |
| `ci/check_engineering_guards.sh` | 规则 1、2、10 与 **规则 11（固定字号 + `hc-allow-fixed-font` 豁免）**扩大覆盖 `Apps/Widgets/Sources` 与 `Apps/iOS/Shared`；将 `Apps/iOS/Shared` 加入 L88–94 `STAGE2_SCAN_DIRS`（覆盖规则 8、8b、9） |
| `ci/test_project_capabilities.rb` | 更新 L62/L117，改用解析各目标 `PBXSourcesBuildPhase` 核验源码归属；扩展组合验证（覆盖 `HAPPYCLAW_SYSTEM_EXTENSIONS` / `HAPPYCLAW_APNS` / `HAPPYCLAW_ICLOUD_KVS` / `HAPPYCLAW_TIME_SENSITIVE` / `HAPPYCLAW_MAC_APNS`，确认 `ext=NO` 时两系统 Live Activity plist 键为关闭态且 iOS APNs 不污染未签名 macOS） |
| `ci/audit_regression_test.rb` | Stage 0（A0）提前移除 L280 旧 `FleetDesignTokens.swift` 不存在断言（避免 A2 阶段性红灯）；Stage 2（A4）同步更新 **L76（带真实执行目标与能力指纹的 `mark-tested` context 断言）** 与 L147–148 为正向校验（保留禁止 `HappyClawWatch` 断言） |
| `ci/ensure_apple_capabilities.rb` | L278 关闭值统一归一化为 `'NO'`；更新全部旧 `''` 自测预期（含 L646–648、L688–704、L732–734、L767–769）为 `'NO'`；支持 `--platform ios\|macos`（macOS 对齐 `com.apple.developer.aps-environment`）、非严格降级与 `TIME_SENSITIVE` 探测；在 `GITHUB_STEP_SUMMARY` 同时输出 `requested` 与 `resolved` 能力矩阵 |

### 5.2 TestFlight 发布签名、真实执行证据缓存与无条件双向审计（`release.yml` & `ios-ci.yml`）

1. **分离 `requested / resolved / executed / verified_targets` 杜绝未测组合标绿**：
   - 统一由单一规范化函数生成能力指纹并按**实际验证过的目标平台（`targets=ios` / `macos` / `both`）**严格记账：
     ```text
     Release tests (targets=<ios|macos|both>,ext=<Y|N>,apns=<Y|N>,icloud=<Y|N>,ts=<Y|N>,mac_apns=<Y|N>)
     ```
   - `release.yml` 与 `ios-ci.yml`（含 `workflow_call.inputs`）全链路透传全部 5 维能力输入与目标平台（移除 `ios-ci.yml:70, 755–757` 中对 `HAPPYCLAW_APNS`/`HAPPYCLAW_ICLOUD_KVS` 的硬编码置空）；修改 `ios-ci.yml:838` 为 `[[ "${HAPPYCLAW_SYSTEM_EXTENSIONS:-NO}" != "YES" ]]`；删除 `release.yml:447–450` 冗余的第一次 `ruby ci/generate_project.rb`。
   - **真实执行证据四铁律**：
     1. 触发 `macos`/`mac-testflight` 发布或 `mac_apns=Y` 时，**强制显式执行** `ios-ci.yml` 中的 macOS 构建验证 job（不再依赖手动 `run_macos` 或 PR 标签）；
     2. 仅当目标平台对应测试 job 真实以 `conclusion == 'success'` 完成（被 `skipped`、未执行或 `continue-on-error` 允许失败的 job **绝不贡献**已验证证明）时，才记录该 `verified_targets` 的 `executed_fingerprint`；
     3. **`skip_tests == true` 严禁写入任何新的成功 commit status**；
     4. 若 `testflight` / `mac-testflight` 阶段非严格降级导致 `resolved_fingerprint != executed_fingerprint`：严格模式（`vars.STRICT_CAPABILITIES == 'YES'`）直接 fail-fast；非严格模式必须检查是否存在匹配 `resolved_fingerprint` 且包含该目标平台的已通过状态，无则强制补跑验证；且源码测试状态与 Post-Export 签名审计**独立分离**，TestFlight 上传始终强制满足 Post-Export 签名审计。
   - **分阶段启用**：初始合入默认 `vars.ENABLE_SYSTEM_EXTENSIONS == 'YES' && 'YES' || 'NO'`（支持 `inputs.system_extensions == 'on' | 'off'` 覆盖）；首次真实 TestFlight 演练通过后再翻转为默认 `'YES'`（`vars.ENABLE_SYSTEM_EXTENSIONS == 'NO'` 可一键回滚）。
2. **发布前置准备与无条件 Post-Export 双向审计（iOS `.ipa` + macOS `.pkg`）**：
   - **一次性前置准备**：在 Apple Developer Portal 确认 App Group 容器 `group.io.happyclaw.ios` 已创建并关联至 `io.happyclaw.ios`、`io.happyclaw.ios.widgets`、`io.happyclaw.ios.share` 三个显式 Bundle ID。
   - （既有 `ci/check_binary_symbols.sh --archive` 已在 `release.yml` L522/L745/L1084 递归扫描 `*.appex`，不重复新增。）
   - **iOS `exportArchive` 后无条件双向审计（按最终 `resolved` 5 维变量）**：
     - **扩展维度**：`ext == YES` 断言 `HappyClaw.app`（App Group 无重复、共享 Keychain Group，且最终产物 `Info.plist` 中 `NSSupportsLiveActivities` 与 `NSSupportsLiveActivitiesFrequentUpdates` 均为真实 **Boolean `true`**，不仅查 build setting 字符串）、`PlugIns/HappyClawWidgets.appex`（有效签名、`com.apple.widgetkit-extension`、App Group 匹配、**不要求共享 Keychain Group**）、`PlugIns/HappyClawShare.appex`（有效签名、App Group 与共享 Keychain Group 均匹配）；**`ext != YES`（回滚态）全量反向断言**：不存在两份 `.appex`、`HappyClawExtensionsEnabled = NO`、`HappyClawLiveActivitiesEnabled = NO`、两系统 Live Activity 键在最终 `Info.plist` 中为 Boolean `false` 或不存在、主 App entitlements 无预期外扩展共享组；
     - **APNs / iCloud / Time Sensitive 维度（各自独立正反向断言）**：为 `YES` 断言含 iOS 对应 entitlement（`aps-environment = production`、`com.apple.developer.ubiquity-kvstore-identifier`、`com.apple.developer.usernotifications.time-sensitive = true`），为 `NO` 反向断言**不含**该键。
   - **macOS `mac-testflight` 后解包 `.pkg` 双向审计**：使用 `pkgutil --expand-full` 解包导出 `.pkg`，核验内部 `.app/Contents/Info.plist`、`embedded.provisionprofile` 与 `codesign -d --entitlements -`（核验 Bundle ID、**macOS 专属键 `com.apple.developer.aps-environment = production`** 当且仅当 `mac_apns == YES` 且关闭时反向断言该键不存在、App Sandbox 与网络权限）。

---

## 6. 测试与验证矩阵

### 6.1 服务端测试矩阵（`happyclaw` 仓库，全部放入 `tests/`）

| 测试文件 | 核心覆盖场景 |
| --- | --- |
| `tests/apns-http2-pool.test.ts` | 完整 `poolKey` / single-flight / 代际摘除 / 代理错误不降级 / 日志零泄露；双界并发 + 含 draining 全池上限 + **DRR 分口径验证（禁用 aging 长期严格 `4:2:1:1`、启用 aging 2000ms 迁入顺序与 10s deadline、`remoteMax=0` 恢复与紧急区耗尽）** + 三层重试隔离（`unknown` 不在传输层盲重发）；`GOAWAY` / `REFUSED_STREAM` / `closeAll()` 退出与 rollout 清理；**`router_state` 严格滚动 20m `lastBootReissueAtSec`（覆盖 t=1199/1201 边界、连续崩溃与 rollout 交接）** + 墙钟回拨；UUID `registration_id` 全链路（旧协议隔离 `binding_id IS NULL`、同绑定幂等、Relay 严格 410）、发前复核（含 `full_preview_lease_until_ms` 与明文 `apns-expiration` 截断）、`BadDeviceToken` 独立配置核验 + **`last_success_at_ms IS NULL OR last_success_at_ms < :attempt_started_at_ms`** + 样本 `<10` 单条观测与 `>=10` 熔断；`last_success_at` 双写 |
| `tests/apns-live-activity-store.test.ts` | 单一原子事务 **v97→v98** 迁移（7 张新表、`typeof(privacy_epoch)='integer'` 拒绝浮点 `1.5` 与 `1000000000`、8 列回填 + 双非空触发器、`work_items.version`、中途抛错原子回滚）；**独立 `apns_device_installations` 高水位与绑定复用反例**：`A(10) → B(11) → B 登出 → 迟到 A(10)`、冷恢复同 epoch 复用不删 LA 状态、`409 rebind_required` 受控重绑、旧异步任务收到 `409` 不得自增 epoch；**`start` 可恢复生命周期 vs 单活动永久终止 + 幂等重放与实时权威分离**（覆盖 **`首次成功 → 响应丢失 → 410 → F2 建立 → F1 原请求重放`** 返回 `should_end: true` 且不推进 `binding_token_revision`、先验有效绑定、`scope='device'` `delete_op_id` 重试幂等）；**`apns_device_policies` 持久化 `/reconcile`**（首次无状态行对账落盘 + 同 gen 同载重放返缓存响应 + Activity X=50/Y 轮换 1→2 边界拒删 + 保护未过期远端 `start_pending` 与权威完结 `ending`）；7 表改密迁移；**真实 `v98 → 降级 v97 → v97 原生写入 → 二次升回 v98` 全链路 + 故障注入回滚** |
| `tests/apns-fleet-aggregator.test.ts` | 真实 `WorkStage` 7 态映射（`deriveWorkStage`）+ `AskUserQuestion` 复用 `listPendingQuestionsForUser`；`accountHash` 向量 `096ef27f70ecc78e` & `bindingTag` 向量 `cf4c4732fd3b8f8a`；**四套 SQL 模板（A/B1/B2/C 统一 `RETURNING`，含模板 A `start_pending → active` 原子清零 `start_retry_count_in_cycle` 与 `next_start_allowed_at_ms`）** + 完整状态×事件矩阵（含首次超时不增重试计数、15m 冷却后 5s 巡检恰好 1 次额外重试、**任务清零按投递阶段直接取消 `pending`/`claimed` Outbox 复位 `idle` 且禁止无活跃任务时迟到接管**、**`PUT /device-policy` 推进 `privacy_epoch` 同事务复位旧 `start_pending` 消除 25m 悬挂**、`ending` 5 类终结语义 + 墓碑过期后仍凭当前权威实例强制收口旧岛）；**Outbox 6 态（含 `unknown`）+ `EXISTS` 守卫（含 `s.pending_end = 0`）+ 统一 `start` `apns-expiration` 公式（覆盖启动剩余 8m、明文租约剩余 3s）+ 四点故障注入**（含 `src/rollout.ts:499–500` 激活回调顺序）；**独立 `sendToBoundDeviceSockets`**；**全部 6 份递归 sorted-key 规范 Golden Fixtures**（152/160/795/500/221/513/220/3479 B）与 CJK/ZWJ 极限；20m / 2 次每小时静默限频 |
| `tests/push-routes.test.ts`、`tests/apns-push.test.ts`、`tests/push-session-rotation.test.ts`、`tests/routes-work-items.test.ts`、`tests/work-item-service.test.ts`、`tests/db-upgrade-safety.test.ts` | 全部 REST 端点（含 **`APNS_HIDE_PREVIEW` 参数化真值测试 `true / 1 / yes / on / " TRUE "` 复用 `parseOptionalBool`**，验证无可用推送通道时 `getApnsStatus` / `GET /status` / `device-bind` / `device-policy` / `device-presence` / WS 仍真实返回 `hide_preview=true` & `global_hide_preview=true`，且保留既有 Direct/Relay 默认语义；`/update-token` 四类精准分流验证非主活动与旧实例绝不修改当前权威状态行与 `primary_activity_id`；`POST /device-presence` 默认不续明文租约；策略 PUT 失败 + presence 成功时旧明文租约按期失效；`start_pending` 无 Outbox 行任务清零置 `pending_end=1` 与隐私世代推进所置 `pending_end=1` 不被普通新任务重启清除）；**自包含 `approvalToken` + 单一 `BEGIN IMMEDIATE` 事务全授权核验**；`buildApnsBody` `hidePreview=true` 剥离敏感字段；`CURRENT_SCHEMA_VERSION === 98` |

### 6.2 Apple 端测试矩阵（`happyclaw-apple` 仓库）

| 测试目标 / 门禁 | 核心覆盖场景 |
| --- | --- |
| `HappyClawSessionTests`（含 `SceneRegistryTests.swift`） | `SceneRegistry` 排队携带 `HCSystemRouteTrigger`（`sessionUUID: UUID?` 绑定与 15s 过期失效） |
| `HappyClawKitTests`（含 `SystemSnapshotTests.swift`、`PasskeyAndPushTests.swift`） | 保留 `read() throws` + `readForDisplay()` + 单 FD 循环短读 `65_537 B` 上限；`HCSystemSnapshotContent` 与 `statusUpdatedAt`/`activityUpdatedAt`/`persistedAt` 分离；带 `bindingTag` 的 `entityKey`；`HappyClawAPIClient` 显式 **`APNsRegistrationMode`** 非阻塞状态机（`.unresolved` 立即返回待重试零网络请求 + 绝不形成启动等待环、`.legacyConfirmed`/`.bound` 均单飞冲刷、`.revoked` 清理）+ 净行数 `< 1375`；**会话固定世代 `DeviceBoundEventTransport.connect(request:)` 与 `DeviceSecretRedirectDelegate`**（覆盖 **`301/302/303/307/308`**、跨 origin、HTTPS→HTTP 降级、同 origin 越出授权 `basePath`、带 `device_secret` 请求体重定向、WS 握手跨源重定向、同域 A→B 旧世代隔离）；`LiveActivityPushAPI`、`WorkflowAPI` `/notification-action`、`FleetWebSocketFrame`、`WidgetExtensionCaches`（4 KiB 限长读、`stat` 感知、128 条撤销 ID 满载 2721 B 编解码 + 第 129 条 FIFO 淘汰、`leaseExpiresAtMs`、`minAllowedPrivacyEpoch`、`ENOSPC` 缺失文件 fail-closed） |
| `HappyClawDemoTests` | `DemoHub+PushRoutes.swift` 全量新路由契约测试（含 `device-bind`、`reconcile`、`notification-action`） |
| `HappyClawCoreTests` | **全部 6 份共享 `Fixtures/apns-fleet-golden.json`** 原始字节长度断言（152/795/500/221/513/220/3479 B）+ `[.withoutEscapingSlashes, .sortedKeys]` 重编码等价断言 + 大整型/CJK/ZWJ 边界 + `HCFleetState(wire:)` + 本地 `<= 3584 B`；`HCFleetLifecyclePlanner`；`HCCoalescedRefresh` 显式 `HCRefreshOutcome` 变体（含合并等待者共享同一结果）；`HCControlIntentBridge` 未注册抛错；`HCSystemRoute.voiceAsk` 与 `HCSystemRouteTrigger` |
| `HappyClawFeaturesTests`（含 `SystemIntegrationTests.swift`、`SystemIntegrationCoordinatorTests.swift`、`AppLockSecurityTests.swift`、`Stage1IntegrationTests.swift`、`AlmaUXApprovalDraftStreamTests.swift`、`ReviewFixTests.swift`、`AuditRegressionTests.swift`） | `AppResumeController` 直接调 `InboxWorkflowCoordinator.refreshInboxWithOutcome` 与 `State/InboxQuestionsSync` 驱动双域新鲜度（TTL 复用/取消/部分失败不伪造刷新）；**统一 `canPublishPlaintext` + 本机 7 项门禁 + 跨端 `privacy_epoch` 收敛**（覆盖 **Widget Provider + `View.body` + `EntityQuery` 六组测试**：① 离线关闭 App Lock 保持匿名、② `PUT` 丢响应保持匿名、③ **`APNS_HIDE_PREVIEW=true` 且无可用推送通道时仍收到 `hide_preview=true` 强制 Widget/EntityQuery/LA 全匿名**、④ 旧服务端 `reportsPreviewPolicy=false` 强制匿名、⑤ 明文租约临近过期门禁租约取 `min(globalPreviewConfirmedAtMs + 900_000, fullPreviewLeaseUntilMs)`、⑥ **禁止用超 15m 过期的 `global_hide_preview == false` 反复续签本机明文租约，并覆盖墙钟回拨 1 小时（`ageMs < 0` 与 `nowMs < gate.updatedAtMs` 均强制匿名）以及 WS 先报 `globalHidePreview=true` 收紧后旧在途 presence 迟到返回 `false` 被 `globalPrivacyRequestEpoch` 丢弃**；以及 **`full(2) → 离线开锁 → 离线关锁 → 仅最终 full PUT(minimum_privacy_epoch=4) 成功 → 新实例与 Widget 恢复明文且旧实例永保匿名`**、本地下界逼近 `999_999_999` 主动受控重绑、未知迟到旧远端 `start` 绝不显明、`unlink` 后重启收敛、写门禁后写 Keychain 前崩溃冷启自愈、128 条满载与第 129 条淘汰）；**冷恢复复用原绑定接管远端 `start` 与 9 字段 `ConfirmedDevicePolicy` 全量对齐**；App Lock 行为矩阵（落锁/解锁/改延迟 0 REST、主动开关最多 1 次 PUT、`Stage1IntegrationTests` 保持 0 REST/0 resync）；`HC_WORK_ITEM_APPROVAL_V2` 走 `/notification-action`（旧 `WORK_ITEM_APPROVAL` 仅开详情）；`AppEnvironment` 两条 pending route 延迟消费链保留 `HCSystemRouteTrigger`；`AccountSession+Teardown` 删除全局回退并捕获在途 pending 冲刷的真实 `registrationId` 精确注销；`SocketEventProjector+Fleet` |
| **Debug + Release `-O` + 能力矩阵 + 真机与签名门禁** | 1) `bash ci/run_all_tests.sh`；<br>2) `ruby ci/test_project_capabilities.rb && ruby ci/audit_regression_test.rb && ruby ci/ensure_apple_capabilities.rb --self-test`；<br>3) SwiftPM Release `-O` 全包测试；<br>4) `bash ci/check_engineering_guards.sh && bash ci/check_architecture_guards.sh`；<br>5) `HAPPYCLAW_SYSTEM_EXTENSIONS=YES HAPPYCLAW_APNS=YES HAPPYCLAW_ICLOUD_KVS=YES ruby ci/generate_project.rb` → `dev build` 编过 iOS **Release**（分别验证 `HappyClaw` + `HappyClawWidgets` + `HappyClawShare`）与 macOS **Release**（`HAPPYCLAW_MAC_APNS=NO` & `YES`，核验 `com.apple.developer.aps-environment`）；<br>6) `bash ci/check_binary_symbols.sh --app ...` 扫描主 App 与扩展零弱符号；<br>7) **真机实测（iOS 26 最低支持系统 Release 冷启动 + iOS 27）**：① 旧版 `HappyClawStatus` 无损升级 + 非可选 `.all` 实体 + 视图渲染期门禁复核；② 控制中心 / 锁屏 / Action Button 冷启动 3 个 `ControlWidget`；③ App 强退后 Direct `.p8` 真实 `start` 唤醒冷恢复复用绑定接管 → `update` → `end` + 离线开锁再关锁重启旧岛永不重现 + A→B→A `bindingTag` 隔离；④ iOS 27 限宽紧凑态与锁屏高度；⑤ Instruments Release 6 组件+灵动岛并发峰值内存 ≤ 30 MB；⑥ TestFlight 演练 iOS `.ipa`（`on`/`YES` & `off`/`NO`）与 macOS `.pkg`（`com.apple.developer.aps-environment`）正反向全断言绿灯 |

---

## 7. 零冲突多路并行实施拆解清单（Stage 0 → Stage 1A → Stage 1B → Stage 2）

> **文件行数红线保护（已实测）**：`HappyClawAPIClient.swift`（1375 基线 → 成组迁出 Cookie 解析静态辅助至 `HappyClawAPIClient+StaticHelpers.swift` 使本体 ≤ 1360 < 1375，并在本体合法声明 `APNsRegistrationMode` 状态机）、`DemoHub+Routes.swift`（795 → 零改动）、`AppEnvironment.swift`（794 → A0 迁出 `AppEnvironment+Routing.swift` 释放 ~60 行）、`HappyClawWebSocket.swift`（791 → A1 仅 +1 行 case，总 ≤ 792）、`SocketEventProjector.swift`（790 → A1 +1 行占位，A3 替换调用，总 ≤ 792）、`AccountSession+Teardown.swift`（789 → A3 删除全局回退并外提至 `AccountSession+APNsTeardown.swift`，行数**净下降** < 785）、`PasskeyAndPush.swift`（785 → DTO 迁至 `LiveActivityPushAPI.swift`，净增量 ≤ 8 行，总 ≤ 793）。

### 7.0 Stage 0 — 契约、抽象挂载点与守卫基线（独立编译全绿，作为 Stage 1 共同父提交）

| 轨道 | 仓库与分支 | 独占文件清单 | 验收标准 |
| --- | --- | --- | --- |
| **Track A0（Stage 0 基线）** | `happyclaw-apple`<br>分支 `feat/rfc-0002-stage0-contracts-and-guards` | **新增**：<br>- `Packages/HappyClawCore/Sources/HappyClawCore/HCControlIntentBridge.swift`（`@MainActor` 路由桥与 `HCSystemRouteTrigger`（`sessionUUID: UUID?`））<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/LiveActivityHook.swift`（`AccountSessionLiveActivityHook`、`AccountSessionDevicePolicyHook`、`HCLiveActivityDiagnosticSnapshot` 与认证就绪回调契约）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AppEnvironment+Routing.swift`（从 `AppEnvironment.swift` 迁出 `routeSystemAction` 并增加 `trigger:`，释放 ~60 行）<br>**修改**：<br>- `Packages/HappyClawCore/Sources/HappyClawCore/SystemRoute.swift`（新增 `.voiceAsk(workspace: String?)`）<br>- `Packages/HappyClawSession/Sources/HappyClawSession/SceneRegistry.swift`（`pendingRoute` 携带可选 `HCSystemRouteTrigger`）<br>- `Packages/HappyClawSession/Tests/HappyClawSessionTests/SceneRegistryTests.swift`（Trigger 排队单测）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AppEnvironment.swift`（迁出 `routeSystemAction`，并同步打通 **L243–288 `updateScenePhase` 与 L618–643 `consumePendingRouteIfReady` 两条 pending route 消费链**透传 `HCSystemRouteTrigger`）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession.swift`（前置声明 `liveActivityCoordinator`、`devicePolicyCoordinator` 与认证就绪钩子）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/SceneSession+Actions.swift`（`.voiceAsk` 初始穷举分支与 `trigger:`）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/SystemIntegrationCoordinator.swift`（`.voiceAsk` 初始穷举分支）<br>- `ci/check_architecture_guards.sh`（更新 `Widgets` 白名单、新增 `Apps/iOS/Shared` 白名单与写门面禁止，约束 `Apps/Widgets`/`Apps/Shared`/`Apps/iOS/Shared` `if_os = 0`）<br>- `ci/check_engineering_guards.sh`（规则 1/2/10/**11** 扩大覆盖 `Apps/Widgets/Sources` & `Apps/iOS/Shared`，并将 `Apps/iOS/Shared` 加入 `STAGE2_SCAN_DIRS`）<br>- `ci/audit_regression_test.rb`（仅移除 L280 旧 `FleetDesignTokens.swift` 不存在断言，避免 A2 阶段性红灯；L76 与 L147–148 正向断言留待 A4 统一更新） | 不触碰 `project.yml`/`Info.plist`/`Apps/iOS/Shared`；`bash ci/run_all_tests.sh && ruby ci/test_project_capabilities.rb && ruby ci/audit_regression_test.rb && bash ci/check_engineering_guards.sh && bash ci/check_architecture_guards.sh` 全绿后合并为 Stage 1 基线 |

### 7.1 Stage 1A — 服务端全链路（T=0 并行）+ Apple Kit / Core / Demo 模型底座

| 轨道 | 仓库与分支 | 独占文件清单（100% 互斥） | 输入契约与验收标准 |
| --- | --- | --- | --- |
| **Track S1（服务端全链路，T=0 并行）** | `happyclaw`<br>分支 `feat/apns-pool-and-live-activity` | **新增**：<br>- `src/apns-http2-pool.ts`（含 `closeAll()` 退出/rollout 钩子、滚动 `lastBootReissueAtSec`）、`src/apns-live-activity-store.ts`（7 张新表、`binding_token_revision`、四套 SQL 模板 A/B1/B2/C + `RETURNING`、Outbox 完整状态机）、`src/apns-fleet-aggregator.ts`（复用 `listPendingQuestionsForUser`）、`src/apns-live-activity-pusher.ts`<br>- `scripts/downgrade-v98-to-v97.ts`（单事务降级 + 删非确认明文订阅 + `consecutive_bad_token_count=0` + 保留安装高水位）<br>- `tests/fixtures/apns-fleet-golden.json`（含全部 6 份规范 Fixture）<br>- `tests/apns-http2-pool.test.ts`、`tests/apns-live-activity-store.test.ts`、`tests/apns-fleet-aggregator.test.ts`<br>**修改**：<br>- `src/schema-version.ts`（**97→98**）、`docs/fork-patches.md`、`src/types.ts`、`src/web-context.ts`、`src/apns-push.ts`（含 `resolveGlobalHidePreview` 独立于 `resolveApnsConfig` 修复未配置通道误报 `hidePreview:false`、`hidePreview` 剥离敏感字段、统一 `start` 与明文 `apns-expiration` 截断及 `HC_WORK_ITEM_APPROVAL_V2` 自包含 `approvalToken`）、`src/apns-push-store.ts`（旧/新注册隔离、同绑定幂等、双写 `last_success_at`）、`src/routes/push.ts`（含 9 字段 `ConfirmedDevicePolicy`、`minimum_privacy_epoch` 收敛、`global_hide_preview`、复用/重绑 `device-bind`、显式 `renew_full_preview` presence、discriminated union `DELETE`、权威单岛 `/reconcile`）、`src/routes/inbox.ts`（抽取共享 `listPendingQuestionsForUser`）、`src/web-push.ts`、`src/db.ts`（单事务迁移 + 7 表改密迁移 + 二次升级检测）、`src/web.ts`（独立 `sendToBoundDeviceSockets` 绕开 `safeBroadcastLocal`/`safeBroadcast` + 退出 `closeAll()` + 事件挂钩）、`src/index.ts`（挂接 `src/rollout.ts:116, 124` 与 L21237/L21448–21460 的 `active`/`draining` 生命周期控制 Outbox Dispatcher 启停）、`src/work-items.ts`、`src/work-item-store.ts`、`src/work-item-service.ts`、`src/routes/work-items.ts`（专用 `/notification-action` 单一 `BEGIN IMMEDIATE` 全授权事务）<br>- `tests/push-routes.test.ts`、`tests/apns-push.test.ts`、`tests/push-session-rotation.test.ts`、`tests/routes-work-items.test.ts`、`tests/work-item-service.test.ts`、`tests/db-upgrade-safety.test.ts` | 100% 对齐 §2.1–§2.5 契约、6 份递归 sorted-key 规范 Golden Fixtures、独立高水位与冷恢复复用、跨端 `privacy_epoch` 收敛、Outbox 业务有效性 `EXISTS` 与**四点故障注入**、真实 `v98 → v97 写入 → v98` 二次升级测试；`npm run typecheck` + 全部相关 `vitest` 套件 100% 通过 |
| **Track A1（Stage 1A 模型、Wire DTO、传输装饰器、刷新结果与共享契约）** | `happyclaw-apple`<br>分支 `feat/rfc-0002-track-a1-kit-core` | **新增**：<br>- `Packages/HappyClawKit/Sources/HappyClawKit/HappyClawAPIClient+StaticHelpers.swift`（成组迁出 Cookie 解析静态辅助 + HTTP `DeviceSecretRedirectDelegate`，使主文件 ≤ 1360 < 1375）<br>- `Packages/HappyClawKit/Sources/HappyClawKit/LiveActivityPushAPI.swift`（Wire DTO、REST 端点、完整 `APNsPersistedBindingRecord` Keychain 存储，零 Core/Session 逆向依赖）<br>- `Packages/HappyClawKit/Sources/HappyClawKit/FleetWebSocketFrame.swift`<br>- `Packages/HappyClawKit/Sources/HappyClawKit/DeviceBoundEventTransport.swift`（实现真实 `EventTransport.connect(request:)` + 每会话固定 `expectedSessionGeneration` + 归一化 origin/basePath + WS 跨源重定向拒绝 delegate，`< 350` 行）<br>- `Packages/HappyClawKit/Sources/HappyClawKit/WidgetExtensionCaches.swift`（`HCFleetAvatarLookCache` + 7 项校验 + 4 KiB 限长读 + `minAllowedPrivacyEpoch` + 跨重启 `revokedFleetInstanceIds` + `leaseExpiresAtMs` `HCFleetLocalPrivacyGateCache`）<br>- `Packages/HappyClawCore/Sources/HappyClawCore/HCFleetActivityModels.swift`、`HCFleetSnapshotBuilder.swift`、`HCFleetPayloadBudget.swift`、`HCFleetLifecyclePlanner.swift`<br>- `Packages/HappyClawDemo/Sources/HappyClawDemo/DemoHub+PushRoutes.swift`<br>- `Apps/iOS/Shared/HappyClawActivityAttributes.swift`、`Apps/iOS/Shared/HappyClawControlIntents.swift`（Stage 2 入图）<br>- `Packages/HappyClawCore/Tests/HappyClawCoreTests/Fixtures/apns-fleet-golden.json`（含全部 6 份规范 Fixture）<br>- `Packages/HappyClawKit/Tests/HappyClawKitTests/LiveActivityPushAndSnapshotV2Tests.swift`、`Packages/HappyClawCore/Tests/HappyClawCoreTests/HCFleetStateAndBudgetTests.swift`、`Packages/HappyClawDemo/Tests/HappyClawDemoTests/DemoHubLiveActivityTests.swift`<br>**修改**：<br>- `Packages/HappyClawCore/Package.swift`（`.copy("Fixtures")`）、`Packages/HappyClawCore/Sources/HappyClawCore/StateCache.swift`（`HCCoalescedRefresh` 显式 `HCRefreshOutcome` 变体）<br>- `Packages/HappyClawKit/Sources/HappyClawKit/HappyClawAPIClient.swift`（迁出静态辅助 + 本体非阻塞 `APNsRegistrationMode` 状态机）、`Transports.swift`（HTTP/WS 任务重定向 delegate 接入）、`HappyClawWebSocket.swift`（+1 行 case）、`HappyClawWebSocket+Frames.swift`、`SystemSnapshot.swift`（双域新鲜度 + `bindingTag` `entityKey` + 单 FD 短读）、`AppLockKeychainStore.swift`、`PasskeyAndPush.swift`（净增 ≤ 8 行）、`WorkflowAPI.swift`（`/notification-action`）、`InfoPlistFlag.swift`、`Packages/HappyClawKit/Tests/HappyClawKitTests/SystemSnapshotTests.swift`、`Packages/HappyClawKit/Tests/HappyClawKitTests/PasskeyAndPushTests.swift`（显式配置测试注册模式并补 `.unresolved` 零网络请求测试）<br>- `Packages/HappyClawDemo/Sources/HappyClawDemo/DemoHub.swift`<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/SocketEventProjector.swift`（+1 行临时占位） | 基于 A0；零 `SwiftUI`（Kit/Core/Demo）、零 `#if os(`、零 `Date.>=/<=`、全文件达标；`swift test` 覆盖 `HappyClawKit` + `HappyClawCore` + `HappyClawDemo` 且 `swift build --package-path Packages/HappyClawFeatures` 100% 通过；工程与架构守卫全绿 |

### 7.2 Stage 1B — Apple 端两路零重叠并行（基于 A1 基线同时派发）

> **编译与并行纪律**：Stage 1B 两路 Worker 显式文件 0 交集，各路只写代码、单测与秒级静态守卫 / 对应 SwiftPM 包 `swift test`，**禁止各自重编译主 App 或装机**。因 `Apps/iOS/Shared/` 到 Stage 2 才纳入 `project.yml` / `system-extensions.yml`，Stage 1B 的独立验收边界为 SwiftPM 包测试与静态/架构守卫，两个实际 Xcode 目标（`HappyClaw` 与 `HappyClawWidgets`）的独立编译与整合编译统一在 Stage 2（Track A4）合拢后立即执行。

| 轨道 | 仓库与分支 | 独占文件清单（100% 互斥） | 输入契约与验收标准 |
| --- | --- | --- | --- |
| **Track A2（Widgets + 灵动岛 UI + ControlWidgets）** | `happyclaw-apple`<br>分支 `feat/rfc-0002-track-a2-widgets` | **新增**：<br>- `Apps/Widgets/Sources/FleetDesignTokens.swift`（固定字号带 `hc-allow-fixed-font` 受规则 11 守卫）<br>- `Apps/Widgets/Sources/FleetAvatarFace.swift`<br>- `Apps/Widgets/Sources/FleetIslandPrimitives.swift`<br>- `Apps/Widgets/Sources/FleetLiveActivity.swift`（7 项全校验门禁含 `attributes.privacyEpoch >= minAllowedPrivacyEpoch` + 头像缓存）<br>- `Apps/Widgets/Sources/HCWidgetTimelineSupport.swift`（5 项校验 + 双域 `staleAt`）<br>- `Apps/Widgets/Sources/HappyClawStatusWidget.swift`（非可选 `.all` + 视图期二次复核门禁）<br>- `Apps/Widgets/Sources/HappyClawActivityWidget.swift`（视图期二次复核门禁）<br>- `Apps/Widgets/Sources/HappyClawControls.swift`<br>**修改**：<br>- `Apps/Widgets/Sources/HappyClawWidgets.swift`、`Apps/Widgets/README.md` | 仅 import 白名单模块（零 `HappyClawFeatures`/`HappyClawDesignSystem`/`os`）；零硬编码动画、零 `#if os(`、零 `Date.>=/<=`、单文件 `< 800` 行；`bash ci/check_engineering_guards.sh && bash ci/check_architecture_guards.sh && ruby ci/audit_regression_test.rb` 全绿 |
| **Track A3（App 协调器、WS 绑定/消费、路由、隐私与 macOS APNs）** | `happyclaw-apple`<br>分支 `feat/rfc-0002-track-a3-coordinators` | **新增**：<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/APNsDevicePolicyCoordinator.swift`（五态激活、冷恢复复用原绑定、显式能力探测不降级、条件初始策略同步、60s presence 仅在明确 `full && !pendingPolicySync` 时传 `renew_full_preview`、推进 `APNsRegistrationMode` 与安装固定世代 `DeviceBoundEventTransport` 快照）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession+APNsTeardown.swift`<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/SocketEventProjector+Fleet.swift`<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Features/Platform/LiveActivitySettingsSection.swift`<br>- `Apps/iOS/Sources/LiveActivityCoordinator.swift`（跨隔离域仅传 `activityID` 的 `actor HCActivityKitExecutor` + 显式 `timestamp:` + 先 `/snapshot` 后重枚举 `Activity.activities` 再 `/reconcile` + 严禁从 `Activity.activities` 恢复被撤销旧岛）<br>- `Packages/HappyClawFeatures/Tests/HappyClawFeaturesTests/LiveActivityAndWidgetRefreshTests.swift`<br>**修改**：<br>- `Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/APNsPushCenter.swift`（AppKit 分支 + 独立 `HC_WORK_ITEM_APPROVAL_V2` / `HC_APPROVE_WORK_ITEM_V2` / `HC_STOP_WORK_ITEM_V2` + 自包含 `approvalToken`；旧 `WORK_ITEM_APPROVAL` 仅开详情）<br>- `Packages/HappyClawFeatureSupport/Sources/HappyClawFeatureSupport/PreferencesStore.swift`<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/SocketEventProjector.swift`<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession+Teardown.swift`（**完整重构**：删除 L164 全局回退、切 `.revoked`、外提至 `AccountSession+APNsTeardown.swift`、等待 `oldRegistration` 返回真实 `registrationId`，净行数下降 < 785）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/SystemIntegrationCoordinator.swift`（双域新鲜度、`privacy-gate.json` 7 项+4 KiB+Keychain 冗余 `minAllowedPrivacyEpoch`+跨重启 `revokedFleetInstanceIds`+关锁空白名单+写失败 `unlink`、`entityKey` 含 `bindingTag`、`writeGeneration`）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/InboxWorkflowCoordinator.swift`（新增返回 `HCRefreshOutcome` 的 `refreshInboxWithOutcome`）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/InboxQuestionsSync.swift`（完整路径；显式透传 `HCRefreshOutcome` 不吞部分网络失败）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/SceneSession+Actions.swift`<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession+WorkItems.swift`（V2 动作走 `/notification-action` 与 409/404 回退详情）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AppEnvironment+WorkItemNotifications.swift`<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Services/AppLockSecurityBridge.swift`（脱敏不推刷新时间戳、拉黑旧岛写入 `revokedFleetInstanceIds`、写失败 `unlink`、遵守 App Lock REST 行为矩阵）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/State/AppResumeController.swift`（绕过 `Void` 封装直接调 `InboxWorkflowCoordinator.refreshInboxWithOutcome` + 结构化结果聚合 + presence 钩子；**禁止新增未登记 `// MARK:`**）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/HappyClawRootView.swift`、`Features/Platform/APNsSettingsSection.swift`<br>- `Apps/Shared/HappyClawIntents.swift`、`Apps/macOS/Sources/HappyClawMacApp.swift`<br>- `Packages/HappyClawFeatures/Tests/HappyClawFeaturesTests/SystemIntegrationTests.swift`、`SystemIntegrationCoordinatorTests.swift`、`AppLockSecurityTests.swift`、`Stage1IntegrationTests.swift`、`AlmaUXApprovalDraftStreamTests.swift`、`ReviewFixTests.swift`、`AuditRegressionTests.swift`（后两份显式构造测试注册模式，不靠默认 legacy 绕过门禁） | **零改动 `AppStore*.swift`**；基于 A0/A1 通过 `swift test --package-path Packages/HappyClawFeatureSupport` + `HappyClawFeatures`；零 `Task.detached`、零新增 `#if os(`；工程与架构守卫全绿 |

### 7.3 Stage 2 — 单批集成、工程入图与 TestFlight 发布签名轨道

| 轨道 | 仓库与分支 | 独占胶水、构建与 CI 文件 | 验收标准 |
| --- | --- | --- | --- |
| **Track A4（Stage 2 批集成与发布打通）** | `happyclaw-apple`<br>分支 `feat/rfc-0002-apns-live-activity-widgets-integration` | 合拢 A0 + A1 + A2 + A3，并独占修改：<br>- **新增** `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AppEnvironment+LiveActivity.swift`（在冷恢复 `.live` 与交互登录 `commitAuthenticatedSession` 接入五态激活，并为每个 `AccountSession` 装配绑定自身固定 `sessionGeneration` 的 `DeviceBoundEventTransport` 与 HTTP 重定向防护）<br>- **新增** `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession+LiveActivityTeardown.swift`<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AppEnvironment.swift`（装配每会话 transport 并在认证就绪点加 ≤ 4 行委托，总 `< 748` 行）<br>- `Packages/HappyClawFeatures/Sources/HappyClawFeatures/Session/AccountSession.swift`（`close(reason:)` 同步阶段调 `prepareForClose` 并排空后停岛清理）<br>- `Apps/iOS/Sources/HappyClawApp.swift`（`init()` 注册 `HCControlIntentBridge`、注入 `LiveActivityCoordinator`、单一 async `didReceiveRemoteNotification` 签名）<br>- `.gitignore`（纳入 `Apps/macOS/HappyClawMac.generated.entitlements`）<br>- `project.yml`、`Apps/iOS/Info.plist`、`Apps/iOS/system-extensions.yml`、`Apps/macOS/Info.plist`<br>- `ci/generate_project.rb`、`ci/ensure_apple_capabilities.rb`、`ci/test_project_capabilities.rb`、`ci/audit_regression_test.rb`（更新 L76 带 `targets` + 5 维真实执行能力指纹断言与 L147–148/L280 正向断言）<br>- `.github/workflows/release.yml`、`.github/workflows/ios-ci.yml`（分离 `requested/resolved/executed/verified_targets`、macOS 显式构建、`skip_tests` 不写缓存、iOS `.ipa` + macOS `.pkg` `com.apple.developer.aps-environment` 双向审计） | 1) `bash ci/run_all_tests.sh` 100% 通过；<br>2) `ruby ci/test_project_capabilities.rb && ruby ci/audit_regression_test.rb && ruby ci/ensure_apple_capabilities.rb --self-test` 100% 通过；<br>3) SwiftPM Release `-O` 全量测试通过；<br>4) `bash ci/check_engineering_guards.sh && bash ci/check_architecture_guards.sh` 100% 通过；<br>5) `HAPPYCLAW_SYSTEM_EXTENSIONS=YES HAPPYCLAW_APNS=YES HAPPYCLAW_ICLOUD_KVS=YES ruby ci/generate_project.rb` → `dev build` 编过 iOS Release（分别验证 `HappyClaw` + `HappyClawWidgets` + `HappyClawShare` 目标）& macOS Release（`HAPPYCLAW_MAC_APNS=NO` & `YES`），且 `ci/check_binary_symbols.sh` 零告警；<br>6) 完成 §6.2 全部真机实测清单（含 iOS 26 Release 冷启动、30 MB Instruments 并发峰值、控制中心冷启动、App 强退后 Direct `.p8` 唤醒冷恢复复用接管、离线开锁再关锁重启旧岛不重现、TestFlight iOS `.ipa` + macOS `.pkg` `com.apple.developer.aps-environment` 正反向全断言与回滚演练）；<br>7) 合入 `main` 前完成本地 Opus 终审且满足本 RFC 硬门槛：**score ≥ 92 且 0 Blockers** |
