import AppIntents
import HappyClawCore
import HappyClawFeatures
import HappyClawFeatureSupport

@MainActor
enum HappyClawIntentRouter {
    /// Routes an App Intent through the active `AppEnvironment` → `SceneRegistry` → `SceneSession`
    /// without pinning a static `AppStore` reference (RFC-0001 Amendment 1 §3 / R0-8.6).
    static func run(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        environment explicitEnvironment: AppEnvironment? = nil,
        trigger: HCSystemRouteTrigger? = nil
    ) async throws {
        let appLock = appLock ?? .shared
        guard !appLock.effectiveIsLocked else { throw IntentFailure.appLocked }
        guard let environment = explicitEnvironment ?? AppEnvironment.active else {
            throw IntentFailure.unavailable
        }
        // Cold launch restoration owns its AccountSession; wait for `.restoring` / `.authenticating`
        // without creating a second login.
        for _ in 0..<100 {
            guard !appLock.effectiveIsLocked else { throw IntentFailure.appLocked }
            if environment.currentSession?.state == .restoring {
                try await Task.sleep(for: .milliseconds(100))
            } else if case .authenticating = environment.activeStore.connectionState {
                try await Task.sleep(for: .milliseconds(100))
            } else {
                break
            }
        }
        guard !appLock.effectiveIsLocked else { throw IntentFailure.appLocked }
        let resolvedTrigger = trigger ?? .trustedAppIntent(now: environment.now())
        guard await environment.routeSystemActionForIntent(
            route,
            send: send,
            appLock: appLock,
            trigger: resolvedTrigger
        ) else {
            throw IntentFailure.unavailable
        }
    }

    enum IntentFailure: Error, CustomLocalizedStringResourceConvertible {
        case unavailable
        case appLocked
        var localizedStringResource: LocalizedStringResource {
            switch self {
            case .unavailable:
                return "操作未完成，请在 HappyClaw 中登录并查看提示后重试。"
            case .appLocked:
                return "HappyClaw 已锁定，请先解锁应用后再试。"
            }
        }
    }
}

struct StartHappyClawTask: AppIntent {
    static let title: LocalizedStringResource = "在 HappyClaw 发起任务"
    static let description = IntentDescription("在指定工作区发送提示词。工作区可填精确名称或 ID。")
    static let openAppWhenRun = true
    @Parameter(title: "工作区") var workspace: String
    @Parameter(title: "提示词") var prompt: String
    @Parameter(title: "新会话", default: true) var newSession: Bool
    @MainActor func perform() async throws -> some IntentResult {
        try await HappyClawIntentRouter.run(.newTask(workspace: workspace, prompt: prompt, newSession: newSession), send: true)
        return .result()
    }
}

struct OpenHappyClawSession: AppIntent {
    static let title: LocalizedStringResource = "打开会话"
    static let openAppWhenRun = true
    @Parameter(title: "工作区") var workspace: String
    @Parameter(title: "会话 ID") var sessionID: String
    @MainActor func perform() async throws -> some IntentResult {
        try await HappyClawIntentRouter.run(.session(workspace: workspace, id: sessionID))
        return .result()
    }
}

struct ViewHappyClawPending: AppIntent {
    static let title: LocalizedStringResource = "查看待处理"
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult {
        try await HappyClawIntentRouter.run(.pending)
        return .result()
    }
}

struct HappyClawShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartHappyClawTask(), phrases: ["在\(.applicationName)发起任务"], shortTitle: "发起任务", systemImageName: "sparkles")
        AppShortcut(intent: OpenHappyClawSession(), phrases: ["用\(.applicationName)打开会话"], shortTitle: "打开会话", systemImageName: "bubble.left")
        AppShortcut(intent: ViewHappyClawPending(), phrases: ["查看\(.applicationName)待处理"], shortTitle: "查看待处理", systemImageName: "tray")
    }
}
