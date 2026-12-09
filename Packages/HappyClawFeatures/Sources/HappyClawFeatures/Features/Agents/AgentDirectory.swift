import Foundation
import Observation
import HappyClawKit

/// 只读智能体目录。仅进入智能体页面时加载；同一账号的窗口共用快照，搜索与选中项仍由各窗口持有。
@MainActor
@Observable
final class AgentDirectory {
    private(set) var profiles: [AgentProfile] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    @ObservationIgnored private var lastRefresh: Date?

    func seed(_ profiles: [AgentProfile]) {
        guard lastRefresh == nil, inFlight == nil else { return }
        updateProfiles(profiles)
    }

    func filteredProfiles(matching input: String, includeModelSummary: Bool = true) -> [AgentProfile] {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return profiles }
        return profiles.filter {
            $0.name.lowercased().contains(query)
                || ($0.identityPrompt?.lowercased().contains(query) ?? false)
                || (includeModelSummary && ($0.modelSummary?.lowercased().contains(query) ?? false))
        }
    }

    func load(for account: AccountSession, force: Bool = false) async {
        guard account.agentDirectory === self, account.taskScope.isActive, !account.isClosed else { return }
        if let inFlight {
            await inFlight.value
            return
        }
        if !force, let lastRefresh, Date().timeIntervalSince(lastRefresh) < 30 { return }

        isLoading = true
        errorMessage = nil
        let task = account.taskScope.spawn { [weak self, weak account] in
            guard let self, let account else { return }
            do {
                let profiles = try await account.readAgentProfiles()
                guard account.taskScope.isActive, !account.isClosed else { return }
                self.updateProfiles(profiles)
                self.lastRefresh = Date()
                account.store.saveStateCacheIfChanged("agent_profiles", value: self.profiles)
            } catch is CancellationError {
                return
            } catch {
                guard account.taskScope.isActive, !account.isClosed else { return }
                if let apiError = error as? HappyClawAPIError,
                   apiError.knownCode?.isMissingRouteCode ?? (apiError.statusCode == 404 || apiError.statusCode == 405) {
                    self.lastRefresh = Date()
                } else {
                    self.lastRefresh = nil
                    self.errorMessage = "加载智能体失败：\(error.localizedDescription)"
                }
            }
        }
        inFlight = task
        await task.value
        inFlight = nil
        isLoading = false
    }

    private func updateProfiles(_ list: [AgentProfile]) {
        var seen = Set<String>()
        profiles = list.filter { seen.insert($0.id).inserted }
    }
}
