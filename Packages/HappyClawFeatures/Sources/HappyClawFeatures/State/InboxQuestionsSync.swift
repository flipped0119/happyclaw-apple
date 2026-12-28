import Foundation
import HappyClawCore
import HappyClawKit
import Observation

/// Open AskUserQuestion state for the inbox: the server's list when it serves
/// `GET /api/inbox/pending-questions`, otherwise bookkeeping for the bounded per-session scan.
@MainActor
@Observable
final class InboxQuestionsStore {
    /// Sessions scanned per refresh when the endpoint is missing, most recently active first.
    static let fallbackSessionLimit = 20
    /// A settled turn's trace is not refetched within this window.
    static let traceTTL: TimeInterval = 120
    /// An older server is asked again after this long, in case it was upgraded.
    static let unsupportedRecheck: TimeInterval = 600

    /// Keyed by session runtime JID. nil while the server list is unknown (never fetched, or unsupported).
    private(set) var serverQuestions: [String: PendingInbox.ServerOpenQuestion]?
    @ObservationIgnored private(set) var unsupportedAt: Date?
    @ObservationIgnored private var traceFetchedAt: [String: Date] = [:]

    func shouldTryEndpoint(now: Date) -> Bool {
        guard let unsupportedAt else { return true }
        return now.timeIntervalSince(unsupportedAt) >= Self.unsupportedRecheck
    }

    func applyServer(_ questions: [PendingQuestionInfo]) {
        var map: [String: PendingInbox.ServerOpenQuestion] = [:]
        for info in questions {
            let key = SessionAddress.runtimeJid(workspaceJid: info.workspaceJid, sessionId: info.sessionId)
            map[key] = PendingInbox.ServerOpenQuestion(title: info.questions.first?.question ?? "智能体等待你回答", turnId: info.turnId)
        }
        serverQuestions = map
        unsupportedAt = nil
    }

    func markUnsupported(now: Date) {
        serverQuestions = nil
        unsupportedAt = now
    }

    func isTraceFresh(_ cacheKey: String, now: Date) -> Bool {
        guard let fetched = traceFetchedAt[cacheKey] else { return false }
        return now.timeIntervalSince(fetched) < Self.traceTTL
    }

    func noteTraceFetched(_ cacheKey: String, now: Date) { traceFetchedAt[cacheKey] = now }

    /// The `limit` most recently active session addresses, skipping `skip`.
    static func recentAddresses(workspaces: [WorkspaceGroup], sessionsByWorkspace: [String: [SessionInfo]],
                                skip: Set<String>, limit: Int) -> [(String, String)] {
        let order = SessionOrdering.Order()
        var candidates: [(jid: String, sid: String, time: TimeInterval)] = []
        for workspace in workspaces {
            for session in sessionsByWorkspace[workspace.jid] ?? [] {
                let key = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: session.id)
                if skip.contains(key) { continue }
                candidates.append((workspace.jid, session.id, order.time(of: session)))
            }
        }
        return candidates.sorted { $0.time > $1.time }.prefix(limit).map { ($0.jid, $0.sid) }
    }
}

private struct InboxSessionRead: Sendable {
    let workspaceJid: String
    let sessionId: String
    let key: String
    let reconcileGen: Int
    let liveGen: UInt64
    let ticket: ThreadStateLedger.FetchTicket
    let page: (messages: [ChatMessage], hasMore: Bool)?
    let traces: [TurnTraceData]
    let error: String?
}

extension AppStore {
    /// Ask the server for its open questions; without the endpoint, read the recent turn of the most
    /// recently active sessions (four in flight at most). Persisted AskUserQuestion steps remain pending
    /// after the runner has settled.
    func refreshInboxQuestions(skipSessionKeys: Set<String> = []) async {
        _ = await refreshInboxQuestionsWithOutcome(skipSessionKeys: skipSessionKeys)
    }

    /// Structured-outcome variant that never swallows partial network failures (RFC-0002 §4.1).
    func refreshInboxQuestionsWithOutcome(skipSessionKeys: Set<String> = []) async -> HCRefreshOutcome {
        let scope = taskScope
        guard scope.isActive, !Task.isCancelled else { return .cancelled }
        guard let client = apiClient else { return .failed }
        let questionsStore = sharedData.inboxQuestionsStore
        var endpointFailed = false
        if questionsStore.shouldTryEndpoint(now: Date()) {
            do {
                if let questions = try await client.fetchPendingQuestions() {
                    guard scope.isActive, !Task.isCancelled else { return .cancelled }
                    questionsStore.applyServer(questions)
                    domainErrors[PlatformDomainKey.inboxQuestions] = nil
                    return .fetchedFresh
                }
                guard scope.isActive, !Task.isCancelled else { return .cancelled }
                questionsStore.markUnsupported(now: Date())
            } catch {
                guard scope.isActive, !Task.isCancelled else { return .cancelled }
                // A transient failure (timeout, 5xx) still shows what the local scan finds,
                // but MUST NOT be reported as a clean fresh fetch.
                endpointFailed = true
                domainErrors[PlatformDomainKey.inboxQuestions] = "提问同步失败：\(error.localizedDescription)"
            }
        }
        let addresses = InboxQuestionsStore.recentAddresses(workspaces: workspaces, sessionsByWorkspace: sessionsByWorkspace,
            skip: skipSessionKeys, limit: InboxQuestionsStore.fallbackSessionLimit)
        let now = Date()
        var errors: [String] = []
        var succeededCount = 0
        await withTaskGroup(of: InboxSessionRead.self) { group in
            var index = 0
            @MainActor func enqueue(_ address: (String, String)) {
                let (jid, sid) = address
                let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
                let reconcileGen = authoritativeMessageReconcileGenBySessionKey[key] ?? 0
                let liveGen = currentLiveMessageGen(for: key)
                let ticket = sharedData.threadLedger.beginFetch(for: key, at: self.now())
                let prefix = turnTraceCacheKey(chatJid: key, turnId: "")
                let freshTurns = Set(turnTracesByKey.keys.filter { $0.hasPrefix(prefix) && questionsStore.isTraceFresh($0, now: now) }
                    .map { String($0.dropFirst(prefix.count)) })
                group.addTask {
                    do {
                        let page = try await client.fetchMessagesPage(workspaceJid: jid, sessionId: sid, limit: 50)
                        var traces: [TurnTraceData] = []
                        var seen: Set<String> = []
                        var traceError: String?
                        for message in page.messages.reversed() where !message.isHiddenFollowUpInTimeline {
                            if !message.isFromMe { break }
                            if message.hasTrace == true, let turn = message.turnId, seen.insert(turn).inserted,
                               !freshTurns.contains(turn) {
                                do { traces.append(try await client.fetchTurnTrace(chatJid: key, turnId: turn)) }
                                catch { traceError = error.localizedDescription }
                            }
                        }
                        return InboxSessionRead(workspaceJid: jid, sessionId: sid, key: key, reconcileGen: reconcileGen,
                            liveGen: liveGen, ticket: ticket, page: page, traces: traces, error: traceError)
                    } catch {
                        return InboxSessionRead(workspaceJid: jid, sessionId: sid, key: key, reconcileGen: reconcileGen,
                            liveGen: liveGen, ticket: ticket, page: nil, traces: [], error: error.localizedDescription)
                    }
                }
            }
            while index < min(4, addresses.count) { enqueue(addresses[index]); index += 1 }
            for await result in group {
                guard scope.isActive, !Task.isCancelled else { group.cancelAll(); return }
                let sessionStillExists = sessionsByWorkspace[result.workspaceJid]?.contains(where: { $0.id == result.sessionId }) == true
                let currentReconcileGen = authoritativeMessageReconcileGenBySessionKey[result.key] ?? 0
                if let page = result.page, sessionStillExists, currentReconcileGen == result.reconcileGen {
                    _ = reconcileLatestMessagesPage(fresh: page.messages, hasMore: page.hasMore, for: result.key,
                        startedAtLiveGen: result.liveGen, ticket: result.ticket)
                    let fetched = result.traces.map { (turnTraceCacheKey(chatJid: result.key, turnId: $0.turnId), $0) }
                    for (cacheKey, _) in fetched { questionsStore.noteTraceFetched(cacheKey, now: now) }
                    // One assignment per batch: turnTracesByKey's didSet copies and re-orders on each write.
                    if !fetched.isEmpty { turnTracesByKey.merge(fetched) { $1 } }
                }
                if let error = result.error {
                    errors.append(error)
                } else if result.page != nil {
                    succeededCount += 1
                }
                if index < addresses.count { enqueue(addresses[index]); index += 1 }
            }
        }
        guard scope.isActive, !Task.isCancelled else { return .cancelled }
        if !errors.isEmpty {
            domainErrors[PlatformDomainKey.inboxQuestions] = "部分会话提问同步失败（\(errors.count)）：\(errors.first ?? "")"
            return succeededCount > 0 ? .partialFailure : .failed
        }
        if endpointFailed {
            return succeededCount > 0 ? .partialFailure : .failed
        }
        domainErrors[PlatformDomainKey.inboxQuestions] = nil
        return .fetchedFresh
    }
}
