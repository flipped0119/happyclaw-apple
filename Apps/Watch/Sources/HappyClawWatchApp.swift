import SwiftUI
@preconcurrency import WatchConnectivity

@main
struct HappyClawWatchApp: App {
    @State private var bridge = WatchBridge()
    var body: some Scene {
        WindowGroup { WatchInboxView().environment(bridge).task { bridge.start(); bridge.refresh() } }
    }
}

@MainActor @Observable
final class WatchBridge: NSObject, WCSessionDelegate {
    var snapshot = HCWatchSnapshot(updatedAt: .distantPast)
    var error: String?
    var notice: String?
    var busy = false
    func start() {
        guard WCSession.isSupported() else { error = "此设备不支持 iPhone 连接"; return }
        WCSession.default.delegate = self; WCSession.default.activate()
    }
    func refresh() { send(nil) }
    func send(_ command: HCWatchCommand?) {
        guard !busy else { return }
        guard WCSession.default.activationState == .activated, WCSession.default.isReachable else { error = "请打开已配对 iPhone 上的 HappyClaw 后重试"; return }
        if command != nil, !snapshot.isFresh() { error = "状态已过期，请刷新"; return }
        do {
            var message: [String: Any] = ["refresh": true]
            if let command { message = ["command": try JSONEncoder().encode(command)] }
            busy = true; error = nil; notice = nil
            WCSession.default.sendMessage(message, replyHandler: { reply in
                let data = reply["snapshot"] as? Data; let error = reply["error"] as? String
                Task { @MainActor in
                    self.busy = false
                    if let error { self.error = error }
                    else if command != nil { self.notice = "操作已完成" }
                    if let data { self.apply(data) }
                }
            }, errorHandler: { error in
                let message = error.localizedDescription
                Task { @MainActor in self.busy = false; self.error = "连接失败，请在 iPhone 检查操作结果：\(message)" }
            })
        } catch { self.error = error.localizedDescription }
    }
    private func apply(_ data: Data) {
        do {
            let value = try JSONDecoder().decode(HCWatchSnapshot.self, from: data)
            if value.updatedAt >= snapshot.updatedAt { snapshot = value }
        }
        catch { self.error = "无法解析 iPhone 数据：\(error.localizedDescription)" }
    }
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        let data = session.receivedApplicationContext["snapshot"] as? Data
        let message = error?.localizedDescription
        Task { @MainActor in
            if let data { self.apply(data) }; if let message { self.error = message }
            self.refresh()
        }
    }
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let data = applicationContext["snapshot"] as? Data else { return }
        Task { @MainActor in self.apply(data) }
    }
}
struct WatchInboxView: View {
    @Environment(WatchBridge.self) private var bridge
    var body: some View {
        NavigationStack {
            List {
                if let error = bridge.error { Text(error).foregroundStyle(.red) }
                if let notice = bridge.notice { Text(notice).foregroundStyle(.green) }
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    if !bridge.snapshot.isFresh(now: context.date) { Text("状态已过期或尚未登录，请刷新").foregroundStyle(.orange) }
                }
                Button("从 iPhone 刷新") { bridge.refresh() }.frame(minHeight: 44).disabled(bridge.busy)
                if bridge.busy { ProgressView("正在处理…") }
                ForEach(["pending", "running"], id: \.self) { kind in
                    Section(kind == "pending" ? "待处理收件箱" : "运行中会话") {
                        ForEach(bridge.snapshot.items.filter { $0.kind == kind }) { item in
                            NavigationLink { WatchItemView(item: item, identity: bridge.snapshot.identity) } label: { VStack(alignment: .leading) { Text(item.title); Text(item.subtitle).font(.caption) } }.frame(minHeight: 44)
                        }
                    }
                }
                if bridge.snapshot.items.isEmpty { Text("暂无待处理或运行中事项") }
            }.navigationTitle("HappyClaw")
        }
    }
}
struct WatchItemView: View {
    @Environment(WatchBridge.self) private var bridge
    let item: HCWatchItem
    let identity: String
    @State private var answers: [String: Set<String>] = [:]
    @State private var confirming: HCWatchCommand.Kind?
    var body: some View {
        List {
            Text(item.title)
            Text(item.subtitle).font(.caption)
            if let error = bridge.error { Text(error).foregroundStyle(.red) }
            if let notice = bridge.notice { Text(notice).foregroundStyle(.green) }
            if !bridge.snapshot.items.contains(where: { $0.id == item.id && $0.revision == item.revision }) { Text("事项已变化，请返回刷新") }
            ForEach(item.questions) { question in
                Section(question.text) {
                    ForEach(question.options, id: \.self) { option in
                        Toggle(option, isOn: Binding(get: { answers[question.id, default: []].contains(option) }, set: { enabled in
                            if enabled {
                                if question.multiSelect { answers[question.id, default: []].insert(option) }
                                else { answers[question.id] = [option] }
                            } else { answers[question.id, default: []].remove(option) }
                        })).frame(minHeight: 44)
                    }
                }
            }
            ForEach(item.actions, id: \.self) { action in
                Button(title(action), role: action == .reject || action == .stop ? .destructive : nil) { confirming = action }.frame(minHeight: 44)
                    .disabled(bridge.busy || identity != bridge.snapshot.identity || !bridge.snapshot.isFresh() || !bridge.snapshot.items.contains(where: { $0.id == item.id && $0.revision == item.revision }))
            }
            if item.actions.isEmpty { Text("请在 iPhone 上查看详情") }
        }.navigationTitle("处理事项")
        .confirmationDialog("确认操作？", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), titleVisibility: .visible) {
            if let action = confirming {
                Button(title(action)) {
                    bridge.send(HCWatchCommand(identity: identity, itemID: item.id, revision: item.revision,
                        kind: action, answers: item.questions.map { Array(answers[$0.id, default: []]).sorted() }))
                }
            }
        }
    }
    private func title(_ action: HCWatchCommand.Kind) -> String {
        switch action { case .answer: "发送选项回答"; case .approve: "批准工作项"; case .reject: "拒绝并停止工作项"; case .stop: "停止运行" }
    }
}
