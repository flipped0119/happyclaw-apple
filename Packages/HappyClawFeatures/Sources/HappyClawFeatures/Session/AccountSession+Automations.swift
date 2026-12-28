import HappyClawKit
import HappyClawSession

/// 迁移期由旧壳提供同一份账号作用域、缓存与反馈端口；Store 不持有 AppStore。
@MainActor
struct AutomationAccess {
    let scope: AccountTaskScope
    let client: HappyClawAPIClient?
    let isAttached: @MainActor () -> Bool
    let saveItems: @MainActor ([AutomationItem]) -> Void
    let showToast: @MainActor (String) -> Void
    let updateBadge: @MainActor () -> Void

    init(store: AppStore) {
        let scope = store.taskScope
        let client = store.apiClient
        self.scope = scope
        self.client = client
        self.isAttached = { [weak store] in
            guard let store else { return false }
            return !scope.isClosed && store.taskScope === scope && store.apiClient === client
                && store.accountSession?.isClosed != true
        }
        self.saveItems = { [weak store] in store?.saveStateCacheIfChanged("automations", value: $0) }
        self.showToast = { [weak store] in store?.showToast($0) }
        self.updateBadge = { [weak store] in
            if let store { store.updateLocalBadge(count: store.pendingInboxCount) }
        }
    }

    func isCurrent() -> Bool { scope.isActive && isAttached() }
}

@MainActor
extension AccountSession {
    func loadAutomations(force: Bool = false) async {
        await automationsStore.loadOverview(access: AutomationAccess(store: store), force: force)
    }

    func loadAutomationTab(force: Bool = false) async {
        await loadWorkItemsQueue(force: force)
    }

    func loadAutomationRuns(id: String) async {
        await automationsStore.loadRuns(id: id, access: AutomationAccess(store: store))
    }

    func toggleAutomation(_ item: AutomationItem) async {
        await automationsStore.toggle(item, access: AutomationAccess(store: store))
    }

    func runAutomationNow(_ item: AutomationItem) async {
        await automationsStore.runNow(item, access: AutomationAccess(store: store))
    }

    func cancelAutomationRun(id: String, run: AutomationRunRecord) async {
        await automationsStore.cancelRun(id: id, runID: run.id, access: AutomationAccess(store: store))
    }

    func markAutomationFailuresRead(id: String, runIDs: [String]? = nil) async {
        await automationsStore.markFailuresRead(id: id, runIDs: runIDs, access: AutomationAccess(store: store))
    }
}
