# 服务端契约样本

这里的 JSON 分为四类（完整清单与锁定提交记录在同目录 `manifest.json`）：

- **`tier: main`** — 对照 `flipped0119/happyclaw` `main`（`7edbd6a1` / `34ecd812`）真实返回或由脚本逐字抽取。
- **`tier: integration`** — 对照 `flipped0119/happyclaw` `apple-ready`（`8ef771f7`，含上游 PR #960–#971）、线上集成分支（`dc137b06`），或 N4a 集成提交（`29b1c67d` / `6f3b6bbd`）的真实协议行为。
- **`tier: fault_injection`**（位于 `resilient/`）— 基于 `main` 真实帧注入畸形元素，用于验证 R0-4.11 逐元素容错解码。
- **`tier: proposed`**（位于 `proposed/`）— **前瞻契约（服务端尚未落地）**，与已验证样本物理隔离，仅用于锁定客户端前瞻兼容路径，不能冒充当前服务端 `main` / `apple-ready` 行为。

样本供 `ServerContractTests.swift`、`ServerContractW7Tests.swift`（REST）和 `ServerContractWebSocketTests.swift`（`/ws`）走客户端真实解码路径。每个文件的 `_source` 键写明对应的路由、服务端函数和出处；客户端解码时会忽略该键。

样本从磁盘读取（`Support/ServerFixture.swift`），不打进 bundle；`Package.swift` 的测试 target
用 `exclude: ["Fixtures"]` 排除这个目录。

## 已验证样本与接口（`main` / `integration`）

| 文件 | Tier | 接口或帧 | 服务端出处 |
| --- | --- | --- | --- |
| `groups.full.json` / `groups.minimal.json` | integration / main | `GET /api/groups`（带 / 不带 `include_sessions`） | `src/routes/groups.ts` `buildGroupsPayload()` |
| `agents.page.full.json` / `agents.page.minimal.json` | main | `GET /api/groups/:jid/agents`（limit / offset / total） | `src/routes/agents.ts` |
| `messages.page.full.json` / `messages.page.nullable.json` | main | `GET /api/groups/:jid/messages` | `src/db.ts` `getMessagesPage()`、`normalizeMessageRow()` |
| `messages.page.same-timestamp.json` / `messages.page.sequence-vs-timestamp.json` | main | 同上，同秒消息与序列号排序 | `src/telegram.ts` / `src/db.ts` |
| `messages.session-required.json` | main | 同上，缺 `agentId` 时的 400（`code: "session_required"`） | `src/routes/groups.ts` |
| `hydrate.full.json` / `hydrate.same-timestamp.json` | integration | `GET /api/groups/:jid/sessions/:sessionId/hydrate` | `src/routes/groups.ts` + `src/session-model-service.ts` `buildSessionModelSelectionView()` |
| `follow-ups.full.json` / `follow-ups.minimal.json` / `follow-ups.empty.json` | main | `GET /api/follow-ups?chatJid=` | `src/db.ts` `normalizeQueuedFollowUpRow()` |
| `context-usage.full.json` / `context-usage.empty.json` | main | `GET /api/groups/:jid/context-usage` | `src/session-context-usage.ts` |
| `automations.full.json` / `automations.nullable.json` | main | `GET /api/automations`（`runAt` 带 `.000Z`） | `src/automation-store.ts`、`src/automation-service.ts` |
| `work-items.full.json` | main | `GET /api/work-items?needs=me` | `src/routes/work-items.ts` + `src/work-items.ts` `WorkItemView` |
| `errors/dedup-conflict.json` | main | `POST /api/messages` 409（仅 `{ error }`，无 `code`） | `src/web.ts` `DEDUP_CONFLICT` |
| `errors/too-many-attempts.json` | main | `POST /api/auth/*` 429（`code: "TOO_MANY_ATTEMPTS"` + `retry_after_seconds`） | `src/routes/auth.ts` `tooManyAttemptsResponse()` |
| `errors/forbidden.json` / `errors/host-mount-admin-required.json` | main | 403（无 code / 带 `code: "HOST_MOUNT_ADMIN_REQUIRED"`） | `src/routes/groups.ts` |
| `errors/session-not-found.json` | integration | `/hydrate` 404（`{ error: "Agent not found" }`） | `src/routes/groups.ts`（`apple-ready` PR #963） |
| `stream-event-types.json` | main | `StreamEventType` 联合类型全集（28 项） | `shared/stream-event.ts`，由 `ci/extract_stream_event_types.py` 抽取 |
| `ws/frame.new-message.seq.json` | integration | 带 `seq` 的 `new_message` 帧 | `src/web.ts` `safeBroadcast()` |
| `ws/ack.latest-zero.json` / `ack.behind.json` / `ack.gap.json` / `ack.no-cursor.json` | integration | 旧版 `ws_resume_ack` 握手与回放 | `src/ws-resume-buffer.ts` `replayAfter()` |
| `ws/ack.stream-initial.json` / `ack.same-stream-ok.json` / `ack.restart-ahead.json` / `ack.user-evicted.json` | integration | `ws_resume_ack` 带 `streamId`（N4a / #120） | 对照 `29b1c67d` 的 `WsResumeBuffer.resume()` 与 `6f3b6bbd` 的服务端回归测试；序号和 UUID 为样本值 |
| `turn-trace.full.json` / `turn-trace.minimal.json` | main | `GET /api/groups/:jid/turn-traces/:turnId` | `src/routes/turn-traces.ts` `presentTurnTrace()`；由 `tools/generate-turn-trace.mts` 生成 |

## 前瞻契约样本（`tier: proposed`，服务端尚未落地）

以下样本位于 `proposed/`，对应 RFC-0001 已规划但当前 `flipped0119/happyclaw` `main`（`7edbd6a1`）与 `apple-ready`（`8ef771f7`）尚未实现的协议扩展；服务端实际合入后应迁移出 `proposed/` 并改为 `main` / `integration`：

| 文件 | 规划路由 / 帧 | 状态说明 |
| --- | --- | --- |
| `proposed/capabilities.integration.json` / `proposed/capabilities.main.json` | `GET /api/capabilities`（R0-4.4） | 当前服务端尚未暴露该路由；客户端运行时仅通过 `GET /api/auth/me` 被动接收能力声明，不主动发 404 请求 |
| `proposed/me.with-capabilities.json` | `GET /api/auth/me` 内嵌 `features`（R0-4.4） | 当前 `/api/auth/me` 不返回 `features` / `capabilities` / `protocolVersion` |

## 依赖尚未合入服务端 main 的接口

下面这些接口只在 `apple-ready` / 集成分支上，服务端 `main` 没有；用 `main` 部署的服务端不提供它们，客户端会走降级路径（例如没有 `/hydrate` 时分别拉消息、追问队列和上下文用量）：

| 接口或字段 | 上游 PR（riba2534/happyclaw） | 样本 |
| --- | --- | --- |
| `Authorization: Bearer`（原生客户端令牌） | #961 | 无 |
| `POST /api/push/apns/register` | #962 | 无 |
| WS `afterSeq`、帧上的 `seq`、`ws_resume_ack`；`GET /api/groups/:jid/sessions/:sessionId/hydrate`；`GET /api/groups?include_sessions=1` | #963 | `ws/*`、`hydrate.*`、`groups.full.json`、`errors/session-not-found.json` |
| `POST /api/auth/pair-codes`、`POST /api/auth/pair-codes/redeem` | #964 | 无 |
| `POST /api/audio/transcribe`、`GET /api/audio/transcribe/status` | #968 | 无 |
| `GET /api/groups` 的 `sessions_limit`、`sessions_page_by_group` | 无上游 PR，只在集成分支（`dc137b06`），建在 #963、#967 之上 | `groups.full.json` |

## 样本生成脚本

- **`stream-event-types.json`**：
  ```bash
  python3 ci/extract_stream_event_types.py <happyclaw>/shared/stream-event.ts 7edbd6a1 main \
    > Packages/HappyClawKit/Tests/HappyClawKitTests/Fixtures/server/stream-event-types.json
  ```
- **`turn-trace.full.json` / `turn-trace.minimal.json`**：
  由 `tools/generate-turn-trace.mts` 把一串 StreamEvent 喂给服务端自己的 `TurnTraceTracker.observe()` / `persist()`（`src/turn-trace.ts`，内部用 `shared/stream-steps.ts`），再用 `presentTurnTrace(record, { includeThinking: true })` 输出；仅用 `tools/turn-trace-db-stub.mts` 在内存替换 `src/db.ts`。

## 已知问题标记

所有历史契约漂移（#107 序列分页、#86 `StreamingStep` `outcome`/`resultFacts`/`from`、`permission_denied`、`freezeForInterrupt`、错误码信封与逐元素容错解码）均已修复，当前 `ServerContractTests` 中不再有 `withKnownIssue` 标记；架构守卫会拦截任何不带 `#<issue>` 编号的新增 `withKnownIssue`。

样本元数据与锁定服务端提交记录在同目录 `manifest.json`，由 `ServerContractW7Tests.fixtureManifestAndProvenance` 校验完整性与隐私安全，由 `ServerContractW7Tests.fixtureFieldCoverage` 校验每个已验证服务端字段均被解码或列入显式忽略清单。
