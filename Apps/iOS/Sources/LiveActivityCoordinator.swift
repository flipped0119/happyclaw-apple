#if os(iOS)
import ActivityKit
import Foundation
import HappyClawFeatures
import HappyClawKit

@MainActor
final class LiveActivityCoordinator {
    static let shared = LiveActivityCoordinator()
    private var revision = UUID()
    private var lastStates: [String: HappyClawActivityAttributes.ContentState] = [:]
    private var failedRequests: Set<String> = []
    private var startedRuns: Set<String> = []
    private var lastRefreshedAt: [String: Date] = [:]

    nonisolated static func isLiveActivityBuildEnabled(in infoDictionary: [String: Any]?) -> Bool {
        HCInfoPlistFlag.isLiveActivitiesBuildEnabled(in: infoDictionary)
    }

    nonisolated static func shouldNotifyUnauthorized(
        allowStart: Bool,
        enabled: Bool,
        areActivitiesEnabled: Bool,
        states: [HCActivitySession]
    ) -> Bool {
        allowStart && enabled && !areActivitiesEnabled && states.contains(where: \.running)
    }

    func reconcile(store: AppStore, allowStart: Bool) async {
        let request = UUID(); revision = request
        let generation = store.systemIdentityGeneration
        let buildSupportsLiveActivities = Self.isLiveActivityBuildEnabled(in: Bundle.main.infoDictionary)
        let enabled = store.liveActivitiesEnabled && buildSupportsLiveActivities
        let states = store.systemActivityStates
        var existing = Activity<HappyClawActivityAttributes>.activities
        for activity in existing {
            guard revision == request, generation == store.systemIdentityGeneration else { return }
            let current = states.first { $0.key == activity.attributes.sessionKey && $0.runID == activity.attributes.runID }
            guard enabled, let current, current.running else {
                let sameIdentity = generation.uuidString == activity.attributes.runID.components(separatedBy: ":").first
                let result = !enabled || !sameIdentity ? "已结束" : (current?.failed == true ? "失败" : "完成")
                let final = HappyClawActivityAttributes.ContentState(tool: result, needsAnswer: false, result: result)
                await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: enabled && sameIdentity ? .after(Date().addingTimeInterval(180)) : .immediate)
                lastStates[activity.id] = nil
                continue
            }
            let content = HappyClawActivityAttributes.ContentState(tool: current.tool, needsAnswer: current.needsAnswer, result: nil)
            if lastStates[activity.id] != content || Date().timeIntervalSince(lastRefreshedAt[activity.id] ?? .distantPast) >= 30 {
                await activity.update(ActivityContent(state: content, staleDate: Date().addingTimeInterval(90)))
                guard revision == request, generation == store.systemIdentityGeneration else { return }
                lastStates[activity.id] = content
                lastRefreshedAt[activity.id] = Date()
            }
        }
        let activitiesAuthorized = ActivityAuthorizationInfo().areActivitiesEnabled
        if Self.shouldNotifyUnauthorized(
            allowStart: allowStart,
            enabled: enabled,
            areActivitiesEnabled: activitiesAuthorized,
            states: states
        ), failedRequests.insert("authorization:" + generation.uuidString).inserted {
            store.showToast("系统尚未允许实时活动，请在系统设置中开启 HappyClaw 实时活动。")
        }
        guard allowStart, enabled, activitiesAuthorized,
              revision == request, generation == store.systemIdentityGeneration else { return }
        existing = Activity<HappyClawActivityAttributes>.activities
        for current in states where current.running {
            guard revision == request, generation == store.systemIdentityGeneration else { return }
            guard !existing.contains(where: { $0.attributes.runID == current.runID && $0.attributes.sessionKey == current.key }),
                  !startedRuns.contains(current.runID + current.key),
                  !failedRequests.contains(current.runID + current.key) else { continue }
            do {
                let state = HappyClawActivityAttributes.ContentState(tool: current.tool, needsAnswer: current.needsAnswer, result: nil)
                let activity = try Activity.request(attributes: HappyClawActivityAttributes(
                    sessionKey: current.key, runID: current.runID, workspace: current.workspace,
                    session: current.session, startedAt: current.startedAt ?? Date(), deepLink: current.url),
                    content: ActivityContent(state: state, staleDate: Date().addingTimeInterval(90)), pushType: nil)
                lastStates[activity.id] = state
                lastRefreshedAt[activity.id] = Date()
                startedRuns.insert(current.runID + current.key)
            } catch {
                failedRequests.insert(current.runID + current.key)
                store.showToast("实时活动启动失败：\(error.localizedDescription)")
            }
        }
    }
}
#endif
