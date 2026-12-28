import Foundation
import HappyClawCore
import HappyClawKit

/// In-memory simulated HappyClaw server implementing `HTTPTransport` and `EventTransport`
/// (RFC-0001 §3.4 / #81).
///
/// Demo sign-in wires `HappyClawAPIClient` and `HappyClawWebSocketClient` directly to a
/// `DemoHub` instance so every REST request and WebSocket frame flows through production
/// JSON encoding/decoding, `MessagePageOrdering`, `StreamTurnReducer`, and `AppResumeController`
/// without demo branches in feature code.
public final class DemoHub: HTTPTransport, EventTransport, @unchecked Sendable {
    public static let host = "demo.happyclaw.example"
    public static let baseURL = URL(string: "https://demo.happyclaw.example")!
    public static let sessionToken = "hc_demo_session_token"

    public struct Configuration: Sendable, Equatable {
        /// Delay between streamed chunks during a scripted reply. Tests set `0` for instant playback.
        public var replyStepDelayMs: Int
        /// Optional synthetic history length added to the primary demo session (`--demo-long-history=N`).
        public var longHistoryCount: Int?
        /// Optional multi-session count per workspace for deterministic scroll-restore / paging scenarios.
        public var extraSessionsPerWorkspace: Int?
        /// Debug-only stress dataset (`--demo-stress`).
        public var enableStressDataset: Bool
        /// Debug-only reconnect reply simulation (`--demo-live-resume`).
        public var simulateLiveResume: Bool
        /// Debug-only double reconcile marker (`--demo-live-resume-double`).
        public var simulateDoubleResume: Bool
        /// 仅供测试按需记录近期请求；正常演示会话不保留请求历史。
        public var recordsRequests: Bool
        /// Simulated network latency for session message reads (`--demo-latency-ms=N`), used to
        /// prove that opening a conversation paints before the network answers.
        public var messageReadLatencyMs: Int
        /// Messages in the primary stress session (`--demo-stress-count=N`, 1…5000).
        public var stressMessageCount: Int
        /// Rich stress content: long Markdown, big code blocks, traces, attachments (`--demo-stress-rich`).
        public var richStress: Bool
        /// Scripted replies stream a long rich answer at token rate (`--demo-long-reply`).
        public var longReplies: Bool
        /// Starts one long streamed reply in the primary session this many seconds after the first
        /// socket connects (`--demo-autostream=N`).
        public var autoStreamDelaySeconds: Int?
        /// Long replies streamed back to back by the auto stream (`--demo-autostream-turns=N`).
        public var autoStreamTurns: Int
        /// Delay between streamed tokens of a long reply (`--demo-token-ms=N`).
        public var streamTokenIntervalMs: Int
        /// Huge code blocks (300 and 1,500 lines) near the end of the stress session, and long
        /// streamed replies that are mostly one big code block (`--demo-stress-code`).
        public var hugeCodeBlocks: Bool
        /// Appends replies with tables and code wider than the screen to the primary session
        /// (`--demo-wide-content`, see `WideContent`), for horizontal-scroll versus swipe-to-quote
        /// and page scrolling UI tests.
        public var wideContent: Bool
        /// Appends a rich Markdown + image verification turn (`--demo-rich-verify`).
        public var richVerify: Bool
        /// Adds background-task workers folded under their parent conversation in the home
        /// workspace (`--demo-work-items`, see `WorkItemFoldingFixtures`).
        public var workItemFolding: Bool

        public init(
            replyStepDelayMs: Int = 180,
            longHistoryCount: Int? = nil,
            extraSessionsPerWorkspace: Int? = nil,
            enableStressDataset: Bool = false,
            simulateLiveResume: Bool = false,
            simulateDoubleResume: Bool = false,
            recordsRequests: Bool = false,
            messageReadLatencyMs: Int = 0,
            stressMessageCount: Int = 360,
            richStress: Bool = false,
            longReplies: Bool = false,
            autoStreamDelaySeconds: Int? = nil,
            autoStreamTurns: Int = 1,
            streamTokenIntervalMs: Int = 35,
            hugeCodeBlocks: Bool = false,
            wideContent: Bool = false,
            richVerify: Bool = false,
            workItemFolding: Bool = false
        ) {
            self.replyStepDelayMs = max(0, replyStepDelayMs)
            self.longHistoryCount = longHistoryCount
            self.extraSessionsPerWorkspace = extraSessionsPerWorkspace
            self.enableStressDataset = enableStressDataset
            self.simulateLiveResume = simulateLiveResume
            self.simulateDoubleResume = simulateDoubleResume
            self.recordsRequests = recordsRequests
            self.messageReadLatencyMs = max(0, messageReadLatencyMs)
            self.stressMessageCount = min(max(1, stressMessageCount), 5_000)
            self.richStress = richStress
            self.longReplies = longReplies
            self.autoStreamDelaySeconds = autoStreamDelaySeconds.map { max(0, $0) }
            self.autoStreamTurns = min(max(1, autoStreamTurns), 20)
            self.streamTokenIntervalMs = min(max(1, streamTokenIntervalMs), 2_000)
            self.hugeCodeBlocks = hugeCodeBlocks
            self.wideContent = wideContent
            self.richVerify = richVerify
            self.workItemFolding = workItemFolding
        }

        public static let standard = Configuration()

        /// Deterministic multi-screen, multi-session scenario for scroll-restore and paging tests (#84 R0-7.4).
        public static func scrollRestoreScenario(
            messageCount: Int = 120,
            sessionsPerWorkspace: Int = 3
        ) -> Configuration {
            Configuration(
                replyStepDelayMs: 0,
                longHistoryCount: messageCount,
                extraSessionsPerWorkspace: max(2, sessionsPerWorkspace)
            )
        }

        #if DEBUG
        public static func fromProcessArguments(
            _ arguments: [String] = ProcessInfo.processInfo.arguments
        ) -> Configuration {
            let prefix = "--demo-long-history="
            let longHistory: Int? = {
                guard let raw = arguments.last(where: { $0.hasPrefix(prefix) })?.dropFirst(prefix.count),
                      let count = Int(raw), count > 0 else { return nil }
                return min(count, 5_000)
            }()
            func intValue(_ prefix: String) -> Int? {
                arguments.last(where: { $0.hasPrefix(prefix) }).flatMap { Int($0.dropFirst(prefix.count)) }
            }
            let latency = intValue("--demo-latency-ms=") ?? 0
            let autoStream = intValue("--demo-autostream=") ?? (arguments.contains("--demo-autostream") ? 3 : nil)
            return Configuration(
                replyStepDelayMs: 180,
                longHistoryCount: longHistory,
                enableStressDataset: arguments.contains("--demo-stress") || arguments.contains("--demo-stress-rich")
                    || arguments.contains("--demo-stress-code"),
                simulateLiveResume: arguments.contains("--demo-live-resume"),
                simulateDoubleResume: arguments.contains("--demo-live-resume-double"),
                messageReadLatencyMs: min(latency, 30_000),
                stressMessageCount: intValue("--demo-stress-count=") ?? 360,
                richStress: arguments.contains("--demo-stress-rich"),
                longReplies: arguments.contains("--demo-long-reply"),
                autoStreamDelaySeconds: autoStream,
                autoStreamTurns: intValue("--demo-autostream-turns=") ?? 1,
                streamTokenIntervalMs: intValue("--demo-token-ms=") ?? 35,
                hugeCodeBlocks: arguments.contains("--demo-stress-code"),
                wideContent: arguments.contains("--demo-wide-content"),
                richVerify: arguments.contains("--demo-rich-verify"),
                workItemFolding: arguments.contains("--demo-work-items")
            )
        }
        #endif
    }

    /// Synchronous frame-0 snapshot decoded directly from `DemoHub`'s real wire JSON payloads
    /// via `JSONDecoder` so startup never bypasses `HappyClawKit` decoding.
    public struct InitialBootstrap: Sendable {
        public let user: UserPublic
        public let capabilities: ServerCapabilities?
        public let workspaces: [WorkspaceGroup]
        public let sessionsByWorkspace: [String: [SessionInfo]]
        public let sessionPagesByWorkspace: [String: HappyClawAPIClient.BundledSessionPage]
        public let selectedWorkspaceJid: String?
        public let selectedSessionId: String?
        public let initialMessages: [ChatMessage]
        public let hasMoreMessages: Bool
        public let contextUsage: ContextUsage
        public let modelSelection: SessionModelSelectionState
        public let files: [WorkspaceFileEntry]
        public let agentProfiles: [AgentProfile]
        public let automations: [AutomationItem]
        public let automationRunsById: [String: [AutomationRunRecord]]
        public let workItems: [WorkItem]
        public let skills: [SkillItem]
        public let audioTranscribeStatus: AudioTranscribeStatus
    }

    struct ActiveTurnState {
        let runId: String
        let sessionKey: String
        let workspaceJid: String
        let sessionId: String
        let task: Task<Void, Never>
        var interrupted: Bool = false
        var partialText = ""
    }

    struct ModelOverrideState {
        var modelConfigId: String?
        var model: String?
        var effort: String?
    }

    struct BufferedFrame {
        let seq: Int
        let text: String
    }

    final class State {
        var user: UserPublic
        var workspaces: [WorkspaceGroup]
        var sessionsByWorkspace: [String: [SessionInfo]]
        var messagesBySessionKey: [String: [ChatMessage]]
        var followUpsBySessionKey: [String: [QueuedFollowUp]]
        var turnTracesByKey: [String: TurnTraceData]
        var contextUsageBySessionKey: [String: ContextUsage]
        var modelOverrideBySessionKey: [String: ModelOverrideState]
        var filesByWorkspaceAndSubpath: [String: [WorkspaceFileEntry]]
        var fileContentsByPath: [String: String]
        var agentProfiles: [AgentProfile]
        var automations: [AutomationItem]
        var automationRunsById: [String: [AutomationRunRecord]]
        var workItems: [WorkItem]
        var workItemEventsByID = DemoHub.defaultWorkItemEventsByID()
        var backgroundTasksBySessionKey: [String: [SessionBackgroundTask]]
        var backgroundTaskOutputsByKey: [String: BackgroundTaskOutputTail]
        var dreamsByWorkspace: [String: WorkspaceMemoryDreamStatus] = [:]
        var memoriesByWorkspace: [String: [WorkspaceMemoryItem]]
        var skills: [SkillItem]
        var mcpServers: [McpServerItem]
        var plugins: [PluginItem]
        var channelAccounts: [ChannelAccountItem]
        var usageSummary: UsageSummary
        var monitorStatus: MonitorSystemStatus
        var nextIngestSequence: Int = 1
        var nextWSSeq: Int = 0
        var streamId: String = "demo-stream-1"
        var wsReplayBuffer: [BufferedFrame] = []
        var wsConnections: [UUID: DemoEventConnection] = [:]
        var uploadChunks: [String: Data] = [:]
        var attachmentBytes: [String: (Data, String)] = [:]
        var workspaceBytes: [String: (Data, String)] = [:]
        var activeChats: [UUID: String] = [:]
        var activeTurns: [String: ActiveTurnState] = [:]
        var dedupMessageByClientId: [String: (content: String, messageId: String, timestamp: String)] = [:]
        var liveResumeCount: Int = 0
        /// `--demo-autostream` was scheduled on the first socket connection.
        var autoStreamScheduled = false
        var recordedRequests: [URLRequest] = []
        var pushState = DemoPushState()

        init(config: Configuration) {
            self.user = HappyClawFixtures.demoUser
            self.workspaces = HappyClawFixtures.workspaces
            self.sessionsByWorkspace = [:]
            self.messagesBySessionKey = [:]
            self.followUpsBySessionKey = [:]
            self.turnTracesByKey = [:]
            self.contextUsageBySessionKey = [:]
            self.modelOverrideBySessionKey = [:]
            self.filesByWorkspaceAndSubpath = [:]
            self.fileContentsByPath = [:]
            self.agentProfiles = HappyClawFixtures.agentProfiles
            self.automations = HappyClawFixtures.automations
            self.automationRunsById = Dictionary(
                HappyClawFixtures.automations.map { ($0.id, HappyClawFixtures.automationRuns) },
                uniquingKeysWith: { _, latest in latest }
            )
            self.workItems = HappyClawFixtures.workItems
            self.backgroundTasksBySessionKey = DemoHub.defaultBackgroundTasksBySessionKey()
            self.backgroundTaskOutputsByKey = DemoHub.defaultBackgroundTaskOutputsByKey()
            self.memoriesByWorkspace = Dictionary(
                HappyClawFixtures.workspaces.map { ($0.jid, HappyClawFixtures.memories) },
                uniquingKeysWith: { _, latest in latest }
            )
            self.skills = HappyClawFixtures.skills
            self.mcpServers = HappyClawFixtures.mcpServers
            self.plugins = HappyClawFixtures.plugins
            self.channelAccounts = HappyClawFixtures.channels
            self.usageSummary = HappyClawFixtures.usageSummary
            self.monitorStatus = HappyClawFixtures.monitorStatus

            seedSessionsAndMessages(config: config)
            seedFiles()
        }

        private func seedSessionsAndMessages(config: Configuration) {
            for (wsIndex, ws) in workspaces.enumerated() {
                #if DEBUG
                if config.enableStressDataset {
                    sessionsByWorkspace[ws.jid] = HappyClawStressFixtures.sessions(
                        workspaceIndex: wsIndex,
                        count: HappyClawStressFixtures.defaultSessionsPerWorkspace
                    )
                    continue
                }
                #endif
                var list = HappyClawFixtures.sessions
                if let extraCount = config.extraSessionsPerWorkspace, extraCount > list.count {
                    for idx in list.count..<extraCount {
                        list.append(
                            SessionInfo(
                                id: "sess-extra-\(wsIndex)-\(idx)",
                                name: "演示会话 #\(idx + 1)",
                                kind: "conversation",
                                status: "idle",
                                createdAt: String(format: "2026-12-05T07:%02d:00Z", min(idx, 59)),
                                lastActiveAt: String(format: "2026-12-05T10:%02d:00Z", min(idx, 59)),
                                lastMessagePreview: "演示历史会话 \(idx + 1)"
                            )
                        )
                    }
                }
                if config.workItemFolding, ws.jid == WorkItemFoldingFixtures.workspaceJid {
                    list += WorkItemFoldingFixtures.sessions
                }
                sessionsByWorkspace[ws.jid] = list
            }
            if config.workItemFolding {
                workItems += WorkItemFoldingFixtures.workItems
            }

            if let primaryWs = workspaces.first?.jid,
               let primarySession = sessionsByWorkspace[primaryWs]?.first?.id {
                let primaryKey = SessionAddress.runtimeJid(workspaceJid: primaryWs, sessionId: primarySession)
                var seeded: [ChatMessage] = []
                #if DEBUG
                if config.enableStressDataset {
                    seeded = config.richStress
                        ? HappyClawStressFixtures.richMessages(chatJid: primaryKey, count: config.stressMessageCount)
                        : HappyClawStressFixtures.messages(chatJid: primaryKey, count: config.stressMessageCount)
                    if config.richStress { seedRichSiblingSessions(workspaceJid: primaryWs, config: config) }
                    if config.hugeCodeBlocks { seeded = HappyClawStressFixtures.withHugeCodeBlocks(seeded) }
                } else {
                    seeded = HappyClawFixtures.initialMessages.map { $0.with { $0.chatJid = primaryKey } }
                    if let count = config.longHistoryCount, count > 0 {
                        seeded.append(contentsOf: Self.makeLongHistory(count: count, chatJid: primaryKey))
                    }
                    if config.wideContent {
                        seeded.append(contentsOf: Self.makeWideContentTurn(chatJid: primaryKey))
                    }
                    if config.richVerify {
                        seeded.append(contentsOf: DemoHub.makeRichVerifyTurn(chatJid: primaryKey))
                    }
                }
                #else
                seeded = HappyClawFixtures.initialMessages.map { $0.with { $0.chatJid = primaryKey } }
                if let count = config.longHistoryCount, count > 0 {
                    seeded.append(contentsOf: Self.makeLongHistory(count: count, chatJid: primaryKey))
                }
                #endif
                assignMonotonicSequences(&seeded)
                messagesBySessionKey[primaryKey] = seeded
                // With simulated latency, give the other sessions a server-only history too, so
                // opening one exercises the "nothing known yet, messages arrive later" path.
                if config.messageReadLatencyMs > 0, let count = config.longHistoryCount, count > 0 {
                    for (wsJid, sessions) in sessionsByWorkspace {
                        for session in sessions {
                            let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: session.id)
                            guard key != primaryKey else { continue }
                            var history = Self.makeLongHistory(count: count, chatJid: key)
                            assignMonotonicSequences(&history)
                            messagesBySessionKey[key] = history
                        }
                    }
                }
                contextUsageBySessionKey[primaryKey] = ContextUsage(
                    usedTokens: 48_200,
                    contextWindow: 200_000,
                    percentage: 24.1,
                    model: "claude-opus-4-6",
                    updatedAt: "2026-12-05T11:29:05.000Z"
                )
                if let traced = HappyClawFixtures.initialMessages.last, let turnId = traced.turnId {
                    turnTracesByKey["\(primaryKey)::\(turnId)"] = TurnTraceData(
                        turnId: turnId,
                        thinking: traced.steps?.first(where: { $0.kind == .thinking })?.text,
                        thinkingDurationMs: 1_800,
                        steps: traced.steps,
                        createdAt: traced.timestamp
                    )
                }
            }
        }

        private func seedFiles() {
            for ws in workspaces {
                filesByWorkspaceAndSubpath["\(ws.jid)::"] = HappyClawFixtures.files
                filesByWorkspaceAndSubpath["\(ws.jid)::Packages"] = [
                    WorkspaceFileEntry(name: "HappyClawKit", path: "Packages/HappyClawKit", type: "directory"),
                    WorkspaceFileEntry(name: "HappyClawDemo", path: "Packages/HappyClawDemo", type: "directory"),
                ]
                filesByWorkspaceAndSubpath["\(ws.jid)::App"] = [
                    WorkspaceFileEntry(name: "HappyClawApp.swift", path: "App/HappyClawApp.swift", type: "file", size: 1_920),
                ]
                filesByWorkspaceAndSubpath["\(ws.jid)::Sources"] = [
                    WorkspaceFileEntry(name: "ChatFeatureView.swift", path: "Sources/ChatFeatureView.swift", type: "file", size: 18_420),
                ]
            }
            fileContentsByPath["ARCHITECTURE.md"] = HappyClawFixtures.reviewText(path: "ARCHITECTURE.md")
            fileContentsByPath["project.yml"] = HappyClawFixtures.reviewText(path: "project.yml")
            fileContentsByPath["App/HappyClawApp.swift"] = HappyClawFixtures.reviewText(path: "App/HappyClawApp.swift")
        }

        #if DEBUG
        /// The next two stress sessions get their own rich histories, so switching sessions
        /// opens long conversations too.
        private func seedRichSiblingSessions(workspaceJid: String, config: Configuration) {
            let siblings = (sessionsByWorkspace[workspaceJid] ?? []).dropFirst().prefix(2)
            for (offset, session) in siblings.enumerated() {
                let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
                var history = HappyClawStressFixtures.richMessages(
                    chatJid: key, count: min(config.stressMessageCount, 600), salt: offset + 1
                )
                assignMonotonicSequences(&history)
                messagesBySessionKey[key] = history
            }
        }
        #endif

        func assignMonotonicSequences(_ messages: inout [ChatMessage]) {
            for idx in messages.indices {
                let seq = nextIngestSequence
                nextIngestSequence += 1
                messages[idx] = messages[idx].with { $0.ingestSequence = seq }
            }
        }

        #if DEBUG
        /// Rows the swipe and scroll UI tests address by accessibility identifier
        /// (`chat-message-<id>`), oldest first (`--demo-wide-content`).
        public enum WideContent {
            /// A reply with prose above a table wider than any screen: the table sits low in the
            /// row, where the row's coordinates differ from the screen's.
            public static let tableReplyID = "demo-wide-table"
            /// A reply that is one code block with a line wider than any screen.
            public static let codeReplyID = "demo-wide-code"
            /// A long reply (over `HCAnswerParts.minimumBytes`) that ends with the wide table: the list
            /// draws it as several part rows, the table in the last one, as in a real long answer.
            public static let longReplyID = "demo-wide-long"
            /// A plain prose reply, the newest message.
            public static let proseReplyID = "demo-wide-prose"
        }

        static func makeWideContentTurn(chatJid: String) -> [ChatMessage] {
            var table = [
                "| 对比项 | 修复前的表现说明 | 修复后的表现说明 | 影响到的范围 | 验证方式与结果 | 涉及的平台与机型 | 发现问题的场景 | 备注与后续计划 | 表尾列标记 |",
                "| --- | --- | --- | --- | --- | --- | --- | --- | --- |",
            ]
            for (index, name) in ["第一行", "第二行", "第三行", "第四行", "第五行", "第六行"].enumerated() {
                table.append("| \(name) | 左滑表格会唤起引用助手回复 | 左滑只滚动表格本身 | 对话页全部消息 | 端到端测试第 \(index + 1) 项通过 | iPhone 与 iPad 全部机型 | 长回复中间的宽表格 | 后续补充更多横向内容 | 尾列 \(index + 1) |")
            }
            let filler = (1...4).map { "第 \($0) 段说明：这是一段较长的正文，用来把表格推到回复的下半部分，和真实的长回复一样。" }
            let tableReply = (filler + ["下面这张表格比屏幕宽，可以左右滑动查看全部列。", table.joined(separator: "\n")])
                .joined(separator: "\n\n")
            let longLine = "let marker = \"代码块横向滚动标记\" + " + String(repeating: "\"很长的一行代码\" + ", count: 12) + "\"结尾\""
            let codeReply = (0..<8).map { "\($0 == 0 ? longLine : "let v\($0) = transform(input.items[\($0)], factor: \($0 + 1), label: \"第 \($0) 步的说明文字比较长\")")" }
            let codeText = "```swift\n" + codeReply.joined(separator: "\n") + "\n```"
            let longReply = ((1...30).map { "长回复第 \($0) 段：这是一段较长的正文，用来让这条回复超过分段阈值，被列表拆成几行分别显示，表格落在最后一段里。" }
                + ["长回复末尾的宽表格：", table.joined(separator: "\n")])
                .joined(separator: "\n\n")
            let prose = (1...5).map { "正文第 \($0) 段：在这段文字上左滑应当引用这条回复，上下拖动应当滚动整个对话。" }
                .joined(separator: "\n\n")
            func reply(_ id: String, _ content: String, _ second: Int) -> ChatMessage {
                ChatMessage(id: id, chatJid: chatJid, sender: "happyclaw", senderName: "HappyClaw", content: content,
                            timestamp: String(format: "2026-12-07T09:00:%02dZ", second), isFromMe: true, sourceKind: "sdk_final")
            }
            return [
                ChatMessage(id: "demo-wide-user", chatJid: chatJid, sender: "demo-user-01", senderName: "我",
                            content: "给我一张对比表、一段代码和一段说明。", timestamp: "2026-12-07T09:00:00Z", isFromMe: false),
                reply(WideContent.tableReplyID, tableReply, 5),
                reply(WideContent.codeReplyID, codeText, 10),
                reply(WideContent.longReplyID, longReply, 12),
                reply(WideContent.proseReplyID, prose, 15),
            ]
        }
        #endif

        static func makeLongHistory(count: Int, chatJid: String) -> [ChatMessage] {
            (0..<count).map { index in
                let second = index % 60
                let minute = (index / 60) % 60
                let hour = 12 + (index / 3_600) % 10
                let timestamp = String(format: "2026-12-06T%02d:%02d:%02dZ", hour, minute, second)
                let fromUser = index.isMultiple(of: 2)
                let content = fromUser
                    ? "第 \(index) 轮：帮我看下 `Sources/Module\(index % 17).swift` 里的状态同步，顺便给个结论。"
                    : """
                      第 \(index) 轮结论：

                      - **原因**：缓存键没有带上会话 id，切换后读到旧列表。
                      - **修复**：键改为 `workspace#session`，并在登出时清空。

                      ```swift
                      let key = "\\(workspaceJid)#\\(sessionId)"
                      cache[key] = entries
                      ```
                      """
                return ChatMessage(
                    id: "demo-long-\(index)",
                    chatJid: chatJid,
                    sender: fromUser ? "demo-user-01" : "happyclaw",
                    senderName: fromUser ? "我" : "HappyClaw",
                    content: content,
                    timestamp: timestamp,
                    isFromMe: !fromUser
                )
            }
        }
    }

    public let configuration: Configuration
    /// Concurrency invariant (`@unchecked Sendable`): every read or mutation of `state` MUST occur
    /// inside `lock.withLock`, and every `*Locked` helper may only be invoked while `lock` is held.
    let lock = NSLock()
    let state: State

    public init(configuration: Configuration = .standard) {
        self.configuration = configuration
        self.state = State(config: configuration)
    }

    /// 最近 256 个 HTTP 请求，仅在测试明确开启记录时保留。
    public var recordedRequests: [URLRequest] {
        lock.withLock { state.recordedRequests }
    }

    /// Number of currently open simulated WebSocket connections attached to this `DemoHub`.
    public var activeWebSocketConnectionCount: Int {
        lock.withLock { state.wsConnections.count }
    }

    /// Seeds server-side queued follow-ups for a session (useful for tests exercising `/api/follow-ups`).
    public func seedFollowUps(for sessionKey: String, items: [QueuedFollowUp]) {
        lock.withLock { state.followUpsBySessionKey[sessionKey] = items }
    }

    /// Creates a `HappyClawAPIClient` wired directly to this `DemoHub` via `HTTPTransport`.
    public func makeAPIClient(enableResponseCache: Bool = false) -> HappyClawAPIClient {
        HappyClawAPIClient(
            baseURL: Self.baseURL,
            sessionToken: Self.sessionToken,
            transport: self,
            enableResponseCache: enableResponseCache
        )
    }

    /// Creates a `HappyClawWebSocketClient` wired directly to this `DemoHub` via `EventTransport`.
    public func makeWebSocketClient(
        sleepHandler: (@Sendable (UInt64) async throws -> Void)? = nil
    ) -> HappyClawWebSocketClient {
        HappyClawWebSocketClient(
            baseURL: Self.baseURL,
            sessionToken: Self.sessionToken,
            eventTransport: self,
            sleepHandler: sleepHandler
        )
    }

    /// Paired transports for injecting into `AppStore` or `AccountSession`.
    /// Sets `persistsState: false` so ephemeral demo traffic never leaks into user disk caches,
    /// outbox storage, iCloud KVS, or APNs registrations.
    public var transports: HappyClawTransports {
        HappyClawTransports(http: self, events: self, enableResponseCacheByDefault: false, persistsState: false)
    }

    // MARK: - HTTPTransport

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let latency = configuration.messageReadLatencyMs
        if latency > 0, Self.isSessionMessageRead(request) {
            try await Task.sleep(for: .milliseconds(latency))
        }
        if let pushResponse = handlePushAndNotificationRouteIfMatched(request) {
            return pushResponse
        }
        return handleHTTP(request)
    }

    static func isSessionMessageRead(_ request: URLRequest) -> Bool {
        guard (request.httpMethod ?? "GET") == "GET", let path = request.url?.path else { return false }
        return path.hasPrefix("/api/groups/") && (path.hasSuffix("/hydrate") || path.hasSuffix("/messages"))
    }

    // MARK: - EventTransport

    public func connect(request: URLRequest) -> any EventTransportConnection {
        makeEventConnection(for: request)
    }

    // MARK: - Synchronous Wire-Decoded Bootstrap

    /// Decodes the initial demo state synchronously from `DemoHub`'s real JSON route payloads
    /// through `JSONDecoder`, guaranteeing zero schema drift between initial render and REST calls.
    public func decodeInitialBootstrap() throws -> InitialBootstrap {
        let decoder = JSONDecoder()

        func decoded<T: Decodable>(_ type: T.Type, method: String = "GET", path: String) throws -> T {
            let url = URL(string: Self.baseURL.absoluteString + path) ?? Self.baseURL
            var req = URLRequest(url: url)
            req.httpMethod = method
            let (data, _) = handleHTTP(req, record: false)
            return try decoder.decode(type, from: data)
        }

        let me = try decoded(MeResponse.self, path: "/api/auth/me")

        struct GroupsPayload: Decodable {
            let groups: [String: RawGroup]
            let sessions_by_group: [String: [SessionInfo]]
            let sessions_page_by_group: [String: RawPage]
            struct RawGroup: Decodable {
                let name: String
                let folder: String
                let added_at: String?
                let interaction_mode: String?
                let work_mode: String?
                let kind: String?
                let is_home: Bool?
                let is_my_home: Bool?
                let execution_mode: String?
                let agent_profile_id: String?
                let agent_profile_name: String?
                let icon_emoji: String?
                let agent_profile_avatar_emoji: String?
                let pinned_at: String?
                let lastMessageTime: String?
                let read_only: Bool?
                let custom_cwd: String?
                let can_modify: Bool?
            }
            struct RawPage: Decodable {
                let total: Int
                let limit: Int?
                let hasMore: Bool
            }
        }
        let groupsEnv = try decoded(GroupsPayload.self, path: "/api/groups?include_sessions=1")
        let workspaces: [WorkspaceGroup] = groupsEnv.groups.map { jid, raw in
            WorkspaceGroup(
                jid: jid,
                name: raw.name,
                folder: raw.folder,
                addedAt: raw.added_at,
                interactionMode: raw.interaction_mode,
                workMode: raw.work_mode,
                kind: raw.kind,
                isHome: raw.is_home,
                isMyHome: raw.is_my_home,
                executionMode: raw.execution_mode,
                agentProfileId: raw.agent_profile_id,
                agentProfileName: raw.agent_profile_name,
                agentProfileAvatarEmoji: raw.agent_profile_avatar_emoji,
                pinnedAt: raw.pinned_at,
                lastMessageTime: raw.lastMessageTime,
                readOnly: raw.read_only,
                customCwd: raw.custom_cwd,
                canModify: raw.can_modify, iconEmoji: raw.icon_emoji
            )
        }.sorted { lhs, rhs in
            let lHome = lhs.isHome == true || lhs.isMyHome == true
            let rHome = rhs.isHome == true || rhs.isMyHome == true
            if lHome != rHome { return lHome }
            return (lhs.lastMessageTime ?? "") > (rhs.lastMessageTime ?? "")
        }

        let sessionPages = groupsEnv.sessions_page_by_group.mapValues {
            HappyClawAPIClient.BundledSessionPage(total: $0.total, limit: $0.limit, hasMore: $0.hasMore)
        }
        let selectedWs = workspaces.first?.jid
        let selectedSid = selectedWs.flatMap { groupsEnv.sessions_by_group[$0]?.first?.id }

        struct MessagesEnv: Decodable { let messages: [ChatMessage]; let hasMore: Bool }
        struct FilesEnv: Decodable { let files: [WorkspaceFileEntry] }
        struct AgentsEnv: Decodable { let profiles: [AgentProfile] }
        struct AutosEnv: Decodable { let automations: [AutomationItem] }
        struct AutoRunsEnv: Decodable { let runs: [AutomationRunRecord] }
        struct WorkItemsEnv: Decodable { let items: [WorkItem] }
        struct SkillsEnv: Decodable { let skills: [SkillItem] }

        var initialMessages: [ChatMessage] = []
        var hasMoreMessages = false
        var contextUsage = ContextUsage(usedTokens: 48_200, contextWindow: 200_000, percentage: 24.1)
        var files: [WorkspaceFileEntry] = []

        if let ws = selectedWs {
            let encWs = ws.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ws
            if let sid = selectedSid {
                // Initial bootstrap fetches full seeded history when stress/long-history is active
                // so scroll-restore and performance UITests see all rows immediately on frame 0.
                let limit = max(50, (configuration.longHistoryCount ?? 0) + 10, configuration.enableStressDataset ? 500 : 50)
                let msgEnv = try decoded(MessagesEnv.self, path: "/api/groups/\(encWs)/messages?agentId=\(sid)&limit=\(limit)")
                initialMessages = MessagePageOrdering.chronological(msgEnv.messages)
                hasMoreMessages = msgEnv.hasMore
                contextUsage = try decoded(ContextUsage.self, path: "/api/groups/\(encWs)/context-usage?agentId=\(sid)")
            }
            files = try decoded(FilesEnv.self, path: "/api/groups/\(encWs)/files").files
        }

        let agentProfiles = try decoded(AgentsEnv.self, path: "/api/agent-profiles").profiles
        let automations = try decoded(AutosEnv.self, path: "/api/automations").automations
        var runsById: [String: [AutomationRunRecord]] = [:]
        for item in automations {
            let encId = item.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.id
            runsById[item.id] = try decoded(AutoRunsEnv.self, path: "/api/automations/\(encId)/runs").runs
        }
        let workItems = try decoded(WorkItemsEnv.self, path: "/api/work-items?needs=me").items
        let skills = try decoded(SkillsEnv.self, path: "/api/skills").skills
        let audioStatus = try decoded(AudioTranscribeStatus.self, path: "/api/audio/transcribe/status")

        return InitialBootstrap(
            user: me.user,
            capabilities: me.capabilities,
            workspaces: workspaces,
            sessionsByWorkspace: groupsEnv.sessions_by_group,
            sessionPagesByWorkspace: sessionPages,
            selectedWorkspaceJid: selectedWs,
            selectedSessionId: selectedSid,
            initialMessages: initialMessages,
            hasMoreMessages: hasMoreMessages,
            contextUsage: contextUsage,
            modelSelection: HappyClawFixtures.demoModelSelectionState,
            files: files,
            agentProfiles: agentProfiles,
            automations: automations,
            automationRunsById: runsById,
            workItems: workItems,
            skills: skills,
            audioTranscribeStatus: audioStatus
        )
    }
}
