#if os(iOS)
import Foundation
@preconcurrency import WatchConnectivity
import HappyClawCore
import HappyClawKit

/// iPhone is the sole API/credential holder. Commands are never queued for later execution.
@MainActor
public final class WatchPhoneCoordinator: NSObject, WCSessionDelegate {
    public static let shared = WatchPhoneCoordinator()
    private weak var environment: AppEnvironment?
    /// Resolved on every use so a replaced account session is picked up automatically.
    private var store: AppStore? { environment?.currentSession.owner }
    private var lastPublishedContent: HCWatchSnapshot?
    private var enabled: Bool {
        HCInfoPlistFlag.isWatchBuildEnabled(in: Bundle.main.infoDictionary)
    }
    public func start(environment: AppEnvironment) {
        guard enabled, WCSession.isSupported() else { return }
        self.environment = environment
        WCSession.default.delegate = self; WCSession.default.activate()
    }
    public func publish(_ content: HCWatchSnapshot) {
        guard enabled, WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isPaired, WCSession.default.isWatchAppInstalled else { return }
        let normalized = HCWatchSnapshot(identity: content.identity, updatedAt: .distantPast, items: content.items)
        guard normalized != lastPublishedContent else { return }
        do {
            let snapshot = try HCWatchSnapshot(identity: content.identity, items: content.items).bounded()
            try WCSession.default.updateApplicationContext(["snapshot": JSONEncoder().encode(snapshot)])
            lastPublishedContent = normalized
        } catch { store?.showToast("Watch 同步失败：\(error.localizedDescription)") }
    }
    nonisolated public func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        let message = error?.localizedDescription
        Task { @MainActor in
            self.lastPublishedContent = nil
            if let message { self.store?.showToast("Watch 连接失败：\(message)") }
            if let store = self.store { self.publish(store.watchContent) }
        }
    }
    nonisolated public func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated public func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    nonisolated public func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let data = message["command"] as? Data
        let reply = WatchReply(replyHandler)
        Task { @MainActor in
            guard let store = self.store else { reply.send(["error": "请先在 iPhone 打开 HappyClaw"]); return }
            let generation = store.systemIdentityGeneration
            do {
                if let data {
                    let command = try JSONDecoder().decode(HCWatchCommand.self, from: data)
                    if let error = await store.performWatchCommand(command) { reply.send(["error": error]); return }
                } else { await store.refreshInbox() }
                guard store.isSystemIdentityCurrent(generation) else
 { reply.send(["error": "账号已切换，请刷新"]); return }
                let content = store.watchContent
                let snapshot = try HCWatchSnapshot(identity: content.identity, items: content.items).bounded()
                reply.send(["snapshot": try JSONEncoder().encode(snapshot)])
                self.publish(content)
            } catch { reply.send(["error": "Watch 操作失败：\(error.localizedDescription)"]) }
        }
    }
}
private final class WatchReply: @unchecked Sendable {
    let handler: ([String: Any]) -> Void
    init(_ handler: @escaping ([String: Any]) -> Void) { self.handler = handler }
    func send(_ response: [String: Any]) { handler(response) }
}
#endif
