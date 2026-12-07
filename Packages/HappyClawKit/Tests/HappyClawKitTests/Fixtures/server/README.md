# 服务端契约样本

这里的 JSON 是服务端（`flipped0119/happyclaw`，`apple-ready` 分支）真实返回的形状，供
`ServerContractTests.swift`（REST）和 `ServerContractWebSocketTests.swift`（`/ws`）走客户端真实的
解码路径。每个文件的 `_source` 键写明它对应的路由和服务端函数；客户端解码时会忽略这个键。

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

每个接口至少一个「字段齐全」样本和一个「可选字段为 null 或缺失」样本。

## 服务端接口变化时怎么更新

1. 在服务端仓库对照上表的函数，看返回字段增删、类型或可空性变化（例如 `git diff <上次版本>..apple-ready -- src/routes src/db.ts src/web.ts src/ws-resume-buffer.ts src/automation-*.ts`）。
2. 改对应样本：新增字段加到 `full` 样本；可能为 null 或省略的字段在 `minimal` / `nullable` 样本里写成 null 或删掉；更新 `_source`。新接口就新建一对样本并加进上表。
3. 在 `ServerContractTests.swift` 或 `ServerContractWebSocketTests.swift` 里补断言，覆盖客户端实际用到的字段。
4. 在装有 Xcode 的机器上跑：`cd Packages/HappyClawKit && swift test --filter ServerContract`，或整体跑 `bash ci/run_all_tests.sh`。

样本里不要放真实的主机名、内网地址、账号或密钥；路径用 `/srv/...` 这类示例值。

## 已知问题标记

客户端和服务端不一致、但这次不改业务代码的地方用 `withKnownIssue` 标出，测试照常通过并在输出里列出。
修好对应问题的 PR 里要去掉标记：被标记的断言一旦通过，Swift Testing 会报 “Known issue was not recorded”，测试失败。

- 消息页内顺序：同一秒内的消息不按服务端顺序反转（`ServerContractTests.messagesPageSameTimestamp`）。

P2 #31（服务端重启后 WS 游标回退）、P2 #32（`runAt` 的 `.000Z`）已在 #77 修复，对应测试直接断言修复后的行为；
编辑器对 `runAt` 的解析和写回在 `HappyClawFeaturesTests/P2AnchorsAndRunAtTests.swift` 里测。
