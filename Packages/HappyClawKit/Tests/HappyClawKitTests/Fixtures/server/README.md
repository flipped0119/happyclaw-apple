# 服务端契约样本

这里的 JSON 是服务端真实返回的形状，以线上部署的集成分支为准（`flipped0119/happyclaw` 的 main 加上尚未合入上游的
riba2534/happyclaw PR #960–#971，以及少量只在集成分支上的提交），供
`ServerContractTests.swift`（REST）和 `ServerContractWebSocketTests.swift`（`/ws`）走客户端真实的
解码路径。每个文件的 `_source` 键写明它对应的路由、服务端函数，以及它依赖的上游 PR（不在服务端 main 上时）；客户端解码时会忽略这个键。

样本从磁盘读取（`Support/ServerFixture.swift`），不打进 bundle；`Package.swift` 的测试 target
用 `exclude: ["Fixtures"]` 排除这个目录。

## 样本与接口

| 文件 | 接口或帧 | 服务端出处 |
| --- | --- | --- |
| `groups.full.json` / `groups.minimal.json` | `GET /api/groups`（带 / 不带 `include_sessions`） | `src/routes/groups.ts` `buildGroupsPayload()` |
| `agents.page.full.json` / `agents.page.minimal.json` | `GET /api/groups/:jid/agents`（limit / offset / total） | `src/routes/agents.ts` |
| `messages.page.full.json` / `messages.page.nullable.json` | `GET /api/groups/:jid/messages` | `src/db.ts` `getMessagesPage()`、`normalizeMessageRow()` |
| `messages.page.same-timestamp.json` | 同上，同一秒内的两条 Telegram 消息 | `src/telegram.ts` 时间戳只到秒 |
| `messages.session-required.json` | 同上，缺 `agentId` 时的 400 | `src/routes/groups.ts` |
| `follow-ups.full.json` / `follow-ups.minimal.json` / `follow-ups.empty.json` | `GET /api/follow-ups?chatJid=` | `src/db.ts` `normalizeQueuedFollowUpRow()` |
| `context-usage.full.json` / `context-usage.empty.json` | `GET /api/groups/:jid/context-usage` | `src/session-context-usage.ts` |
| `automations.full.json` / `automations.nullable.json` | `GET /api/automations`（`runAt` 带 `.000Z`） | `src/automation-store.ts`、`src/automation-service.ts` |
| `ws/frame.new-message.seq.json` | 带 `seq` 的 `new_message` 帧 | `src/web.ts` `safeBroadcast()` |
| `ws/ack.latest-zero.json` | 服务端重启后 `latestSeq: 0` | `src/ws-resume-buffer.ts` `replayAfter()` |
| `ws/ack.behind.json` | `latestSeq` 小于客户端游标 | 同上 |
| `ws/ack.gap.json` | 缓冲已丢帧，`gap: true` | 同上 |
| `ws/ack.no-cursor.json` | 不带 `afterSeq` 连接时的握手 | `src/web.ts` resume 握手 |
| `turn-trace.full.json` / `turn-trace.minimal.json` | `GET /api/groups/:jid/turn-traces/:turnId` | `src/routes/turn-traces.ts` `presentTurnTrace()`；由 `tools/generate-turn-trace.mts` 生成，见下文 |

每个接口至少一个「字段齐全」样本和一个「可选字段为 null 或缺失」样本。

## 依赖尚未合入服务端 main 的接口

线上跑的是集成分支。下面这些接口只在集成分支上，服务端 main 没有；对应 PR 合入上游之前，用 main 部署的服务端不提供它们，
客户端会走降级路径（例如没有 `/hydrate` 时分别拉消息、追问队列和上下文用量）。

| 接口或字段 | 上游 PR（riba2534/happyclaw） | 样本 |
| --- | --- | --- |
| `Authorization: Bearer`（原生客户端令牌） | #961 | 无 |
| `POST /api/push/apns/register` | #962 | 无 |
| WS `afterSeq`、帧上的 `seq`、`ws_resume_ack`；`GET /api/groups/:jid/sessions/:sessionId/hydrate`；`GET /api/groups?include_sessions=1` | #963 | `ws/*`、`groups.full.json` |
| `POST /api/auth/pair-codes`、`POST /api/auth/pair-codes/redeem` | #964 | 无 |
| `GET /api/groups/:jid/agents?limit&offset`（`total`、`hasMore`） | #967 | `agents.page.*` |
| `POST /api/audio/transcribe`、`GET /api/audio/transcribe/status` | #968 | 无 |
| `GET /api/groups` 的 `sessions_limit`、`sessions_page_by_group` | 无上游 PR，只在集成分支（dc137b06），建在 #963、#967 之上 | `groups.full.json` |

其余样本（`groups.minimal`、`messages.*`、`follow-ups.*`、`context-usage.*`、`automations.*`、`turn-trace.*`）的形状在
服务端 main 上也一样。`turn-trace` 里的 `outcome`、`resultFacts`、`from` 来自 main 上的 99239ba1、e378dea6、34ecd812。

## turn-trace 样本怎么生成

两个 `turn-trace` 样本不是手写的：`tools/generate-turn-trace.mts` 把一串 StreamEvent 喂给服务端自己的
`TurnTraceTracker.observe()` / `persist()`（`src/turn-trace.ts`，内部用 `shared/stream-steps.ts`），再按
`GET /api/groups/:jid/turn-traces/:turnId` 的方式用 `presentTurnTrace(record, { includeThinking: true })` 输出。
唯一替换的是 `src/db.ts`：`tools/turn-trace-db-stub.mts` 在内存里提供同样列的 `upsertTurnTrace()` / `getTurnTrace()`。

`turn-trace.full.json` 覆盖：思考、普通工具、被权限拒绝的工具（`outcome: "denied"`）、用户停止时还在跑的工具
（`outcome: "stopped"`，`resultPreview: "已停止"`）、被停止的子任务、`AskUserQuestion`、进展与旁白、正文段（`from`）、
`resultFacts`（退出码与行数、增删行数）。`turn-trace.minimal.json` 是没有思考、只有一个工具步骤的一轮。

重新生成：

1. 在服务端仓库为集成分支建一个临时 worktree，装好依赖（`npm ci`）。
2. 用 `tools/turn-trace-db-stub.mts` 覆盖这个 worktree 的 `src/db.ts`（只为生成样本，不要提交这个改动）。
3. 在服务端 worktree 根目录跑 `npx tsx <本目录>/tools/generate-turn-trace.mts . <本目录>`。
4. 删除临时 worktree。trace 行的 `id` 每次随机，其余内容应当不变；`git diff` 里只看到 id 变化说明服务端没改。

## 服务端接口变化时怎么更新

1. 在服务端仓库对照上表的函数，看返回字段增删、类型或可空性变化（例如 `git diff <上次版本>..<集成分支> -- src/routes src/db.ts src/web.ts src/ws-resume-buffer.ts src/automation-*.ts src/turn-trace.ts shared/stream-steps.ts`）。
   上表 PR 合入上游 main 后，把对应 `_source` 和上表里的说明改掉。
2. 改对应样本：新增字段加到 `full` 样本；可能为 null 或省略的字段在 `minimal` / `nullable` 样本里写成 null 或删掉；更新 `_source`。新接口就新建一对样本并加进上表。
3. 在 `ServerContractTests.swift` 或 `ServerContractWebSocketTests.swift` 里补断言，覆盖客户端实际用到的字段。
4. 在装有 Xcode 的机器上跑：`cd Packages/HappyClawKit && swift test --filter ServerContract`，或整体跑 `bash ci/run_all_tests.sh`。

样本里不要放真实的主机名、内网地址、账号或密钥；路径用 `/srv/...` 这类示例值。

## 已知问题标记

客户端和服务端不一致、但这次不改业务代码的地方用 `withKnownIssue` 标出，测试照常通过并在输出里列出。
修好对应问题的 PR 里要去掉标记：被标记的断言一旦通过，Swift Testing 会报 “Known issue was not recorded”，测试失败。

- 消息页内顺序：同一秒内的消息不按服务端顺序反转（`ServerContractTests.messagesPageSameTimestamp`）。
- StreamSteps 与服务端漂移（`turnTraceStepFieldsKept`）：`StreamingStep` 没有 `outcome`、`resultFacts`、`from`，
  用户停止和权限拒绝都只剩 `status: error`，界面显示成红色失败。
- 实时流（`liveReducerMatchesStoredOutcome`）：`permission_denied` 没有处理，停止时还在跑的工具被记成 `done`；
  服务端存的是 `error` 加 `outcome`。

另外，`StreamingStep` 解码时接受 `tool_call`、`function_call`、`reasoning` 等服务端从不发送的类型别名，`TurnTraceData`
接受 camelCase 信封字段；服务端只发 `thinking | tool | task | text` 和 snake_case 信封。`turnTraceServerVocabulary`
按服务端的词表锁住样本，修 StreamSteps 时可以放心删掉这些别名。

P2 #31（服务端重启后 WS 游标回退）、P2 #32（`runAt` 的 `.000Z`）已在 #77 修复，对应测试直接断言修复后的行为；
编辑器对 `runAt` 的解析和写回在 `HappyClawFeaturesTests/P2AnchorsAndRunAtTests.swift` 里测。
