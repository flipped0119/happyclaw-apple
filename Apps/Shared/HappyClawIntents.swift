import AppIntents
import HappyClawCore
import HappyClawFeatures
import HappyClawFeatureSupport
import HappyClawSession

@MainActor
enum HappyClawIntentRouter {
    /// Routes an App Intent through the active `AppEnvironment` → `SceneRegistry` → `SceneSession`
    /// without pinning a static `AppStore` reference (RFC-0001 Amendment 1 §3 / R0-8.6).
    static func run(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        environment explicitEnvironment: AppEnvironment? = nil,
        expectedAccountID: AccountSessionID? = nil,
        trigger: HCSystemRouteTrigger? = nil
    ) async throws {
        let appLock = appLock ?? .shared
        guard !appLock.effectiveIsLocked else { throw IntentFailure.appLocked }
        guard let environment = explicitEnvironment ?? AppEnvironment.active else {
            throw IntentFailure.unavailable
        }
        switch await environment.executeIntentRoute(
            route, send: send, appLock: appLock, expectedAccountID: expectedAccountID, trigger: trigger
        ) {
        case .succeeded: return
        case .appLocked: throw IntentFailure.appLocked
        case .unavailable: throw IntentFailure.unavailable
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
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "工作区") var workspace: String
    @Parameter(title: "提示词") var prompt: String
    @Parameter(title: "新会话", default: true) var newSession: Bool

    init() {}

    init(workspace: String, prompt: String, newSession: Bool = true) {
        self.workspace = workspace
        self.prompt = prompt
        self.newSession = newSession
    }

    @MainActor func perform() async throws -> some IntentResult {
        let route = HCSystemRoute.newTask(workspace: workspace, prompt: prompt, newSession: newSession)
        do {
            try await HappyClawIntentRouter.run(route, send: true)
            return .result()
        } catch let failure as HappyClawIntentRouter.IntentFailure {
            guard systemContext.currentMode != .foreground else {
                throw failure
            }
            let dialog = Self.foregroundContinuationDialog(for: failure)
            guard systemContext.currentMode.canContinueInForeground else {
                throw needsToContinueInForegroundError(dialog, alwaysConfirm: false)
            }
            try await continueInForeground(dialog, alwaysConfirm: false)
            try await HappyClawIntentRouter.run(route, send: true)
            return .result()
        }
    }

    static func foregroundContinuationDialog(for failure: HappyClawIntentRouter.IntentFailure) -> IntentDialog {
        switch failure {
        case .appLocked:
            return IntentDialog("HappyClaw 已锁定，请打开应用解锁后继续发起任务。")
        case .unavailable:
            return IntentDialog("请打开 HappyClaw 并确认账号连接就绪后继续发起任务。")
        }
    }
}

struct OpenHappyClawSession: AppIntent {
    static let title: LocalizedStringResource = "打开会话"
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @Parameter(title: "工作区") var workspace: String
    @Parameter(title: "会话 ID") var sessionID: String

    init() {}

    init(workspace: String, sessionID: String) {
        self.workspace = workspace
        self.sessionID = sessionID
    }

    @MainActor func perform() async throws -> some IntentResult {
        try await HappyClawIntentRouter.run(.session(workspace: workspace, id: sessionID))
        return .result()
    }
}

struct ViewHappyClawPending: AppIntent {
    static let title: LocalizedStringResource = "查看待处理"
    static var supportedModes: IntentModes { .foreground(.immediate) }

    init() {}

    @MainActor func perform() async throws -> some IntentResult {
        try await HappyClawIntentRouter.run(.pending)
        return .result()
    }
}

struct HappyClawShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartHappyClawTask(),
            phrases: ["在\(.applicationName)发起任务"],
            shortTitle: "发起任务",
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: OpenHappyClawSession(),
            phrases: ["用\(.applicationName)打开会话"],
            shortTitle: "打开会话",
            systemImageName: "bubble.left"
        )
        AppShortcut(
            intent: ViewHappyClawPending(),
            phrases: ["查看\(.applicationName)待处理"],
            shortTitle: "查看待处理",
            systemImageName: "tray"
        )
        AppShortcut(
            intent: HCShowPendingInboxCardIntent(),
            phrases: [
                "在\(.applicationName)查看待处理卡片",
                "打开\(.applicationName)待处理概览"
            ],
            shortTitle: "待处理卡片",
            systemImageName: "tray.full"
        )
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            AppShortcut(
                intent: HCDispatchBackgroundTaskIntent(),
                phrases: [
                    "在\(.applicationName)后台执行任务",
                    "用\(.applicationName)后台运行任务"
                ],
                shortTitle: "后台任务",
                systemImageName: "bolt.horizontal.circle"
            )
        }
        #endif
    }
}
