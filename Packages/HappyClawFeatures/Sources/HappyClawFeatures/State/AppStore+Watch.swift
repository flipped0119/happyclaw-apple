import Foundation
import HappyClawKit
import HappyClawCore

extension AppStore {
    public var watchContent: HCWatchSnapshot {
        guard case .connected = connectionState else { return HCWatchSnapshot(updatedAt: .distantPast) }
        let items = inboxItems.prefix(40).map { item -> HCWatchItem in
            var questions: [HCWatchQuestion] = []
            var revision = item.title
            var actions: [HCWatchCommand.Kind] = []
            switch item.target {
            case .session(let key):
                if item.kind == .question, let step = watchQuestionStep(key: key) {
                    revision = step.id
                    let sourceQuestions = step.questions ?? []
                    if sourceQuestions.count <= 4 && sourceQuestions.allSatisfy({ $0.question.utf8.count <= 512 && $0.options.count <= 12 && $0.options.allSatisfy { $0.utf8.count <= 512 } }) {
                        questions = sourceQuestions.map { HCWatchQuestion(text: $0.question, options: $0.options, multiSelect: $0.multiSelect) }
                    }
                    if !questions.isEmpty && questions.allSatisfy({ !$0.options.isEmpty }) { actions.append(.answer) }
                }
                if item.kind == .running {
                    if let run = activeRunIdBySessionKey[key] ?? reducerBySessionKey[key]?.runStartedAt.map({ String($0.timeIntervalSince1970) }) {
                        actions.append(.stop); revision = run
                    }
                }
                let jid = SessionAddress.split(key).0
                if workspaces.first(where: { $0.jid == jid })?.readOnly == true { actions = [] }
            case .workItem(let id):
                if let work = workItems.first(where: { $0.id == id }) {
                    revision = (work.updatedAt ?? "") + ":" + (work.stage ?? "") + ":" + work.status
                    if work.needsApproval { actions = [.approve, .reject] }
                    if let jid = work.workspaceJid, workspaces.first(where: { $0.jid == jid })?.readOnly == true { actions = [] }
                }
            case .automation: break
            }
            if !canManageCapabilities { actions.removeAll { $0 == .approve || $0 == .reject } }
            if isDemoMode || currentUser?.role == "guest" { actions = [] }
            return HCWatchItem(id: item.id, revision: revision, title: String(item.title.prefix(160)), subtitle: String(item.subtitle.prefix(100)),
                kind: item.kind == .running ? "running" : "pending", questions: questions, actions: actions)
        }
        return HCWatchSnapshot(identity: loginGeneration.uuidString, updatedAt: .distantPast, items: items)
    }
    func watchQuestionStep(key: String) -> StreamingStep? {
        if let step = reducerBySessionKey[key]?.steps.last(where: { $0.toolName == "AskUserQuestion" && $0.status == .running }) { return step }
        for message in (messagesBySessionKey[key] ?? []).reversed() where !message.isHiddenFollowUpInTimeline {
            if !message.isFromMe { return nil }
            let traces = message.turnId.flatMap { turnTracesByKey[turnTraceCacheKey(chatJid: key, turnId: $0)]?.resolvedSteps }
            if let step = (traces ?? message.steps ?? []).last(where: { $0.toolName == "AskUserQuestion" && !($0.questions?.isEmpty ?? true) }) { return step }
        }
        return nil
    }
    public func performWatchCommand(_ command: HCWatchCommand) async -> String? {
        let generation = loginGeneration
        guard command.identity == generation.uuidString, currentUser != nil, currentUser?.role != "guest", !isDemoMode else { return "请在 iPhone 登录真实服务器后刷新" }
        let consumedKey = command.itemID + "|" + command.revision
        guard !sharedData.handledWatchCommands.contains(command.id), !sharedData.consumedWatchItems.contains(consumedKey), !sharedData.watchCommandBusy, !isRefreshingInbox else { return "操作已处理或正在处理，请刷新" }
        sharedData.watchCommandBusy = true
        defer { if loginGeneration == generation { sharedData.watchCommandBusy = false } }
        await refreshInbox()
        guard isCurrentGeneration(generation), let client = apiClient else { return "账号已变化，请刷新" }
        guard domainErrors["inboxQuestions"] == nil, domainErrors["workItems"] == nil else { return "iPhone 未能刷新最新状态，请稍后重试" }
        let current = watchContent
        let snapshot = HCWatchSnapshot(identity: current.identity, items: current.items)
        if let error = command.validationError(snapshot: snapshot) { return error }
        guard let target = inboxItems.first(where: { $0.id == command.itemID }), let watchItem = snapshot.items.first(where: { $0.id == command.itemID }) else { return "事项已失效" }
        // Reserve while in flight; failed requests release the revision so the user can retry.
        sharedData.consumedWatchItems.insert(consumedKey)
        sharedData.handledWatchCommands.insert(command.id)
        if sharedData.handledWatchCommands.count > 256 { sharedData.handledWatchCommands = [command.id] }
        var succeeded = false
        defer {
            if loginGeneration == generation, !succeeded {
                sharedData.consumedWatchItems.remove(consumedKey)
                sharedData.handledWatchCommands.remove(command.id)
            }
        }
        let result: Bool? = await managementValue(key: "watchAction") {
            switch (command.kind, target.target) {
            case (.answer, .session(let key)):
                let (jid, sid) = SessionAddress.split(key)
                guard let sid else { throw ManagementLogic.ValidationError("会话不存在") }
                _ = try await client.sendMessage(workspaceJid: jid, sessionId: sid, content: command.answerText(questions: watchItem.questions), clientMessageId: command.id.uuidString)
            case (.stop, .session(let key)):
                let (jid, sid) = SessionAddress.split(key)
                guard let sid else { throw ManagementLogic.ValidationError("会话不存在") }
                let interrupted = try await client.interruptSession(workspaceJid: jid, sessionId: sid)
                guard isCurrentGeneration(generation) else { throw CancellationError() }
                if !interrupted {
                    runnerStates[key] = "idle"
                    markSessionIdleLocally(workspaceJid: jid, sessionId: sid)
                }
            case (.approve, .workItem(let id)), (.reject, .workItem(let id)):
                let work = try await client.actOnWorkItem(id: id, approve: command.kind == .approve)
                guard isCurrentGeneration(generation) else { throw CancellationError() }
                mergeWorkItem(work)
            default: throw ManagementLogic.ValidationError("不支持此操作")
            }
            return true
        }
        guard isCurrentGeneration(generation) else { return "账号已变化，请刷新" }
        guard result == true else {
            sharedData.consumedWatchItems.remove(consumedKey)
            sharedData.handledWatchCommands.remove(command.id)
            return domainErrors["watchAction"] ?? "操作失败，请刷新状态后重试"
        }
        succeeded = true
        await refreshInbox()
        return nil
    }
}
