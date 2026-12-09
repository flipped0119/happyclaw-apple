import Observation
import HappyClawKit
import HappyClawSession

/// 详情与历史分页只存在于打开该条记忆的页面，错误和加载状态不跨窗口共享。
@MainActor
@Observable
final class WorkspaceMemoryDetailScreenModel {
    let workspaceJid: String
    let itemId: String
    private let accountID: AccountSessionID
    private(set) var item: WorkspaceMemoryItem
    private(set) var versions: [WorkspaceMemoryItem] = []
    private(set) var nextCursor: String?
    private(set) var itemError: String?
    private(set) var versionsError: String?
    private(set) var isLoadingItem = false
    private(set) var isLoadingVersions = false

    init(item: WorkspaceMemoryItem, workspaceJid: String, accountID: AccountSessionID) {
        self.item = item
        self.itemId = item.id
        self.workspaceJid = workspaceJid
        self.accountID = accountID
    }

    func reload(for account: AccountSession) async {
        guard canUse(account), !isLoadingItem else { return }
        isLoadingItem = true
        itemError = nil
        defer { isLoadingItem = false }
        do {
            let current = try await account.readMemoryDetail(workspaceJid: workspaceJid, itemId: itemId)
            guard canUse(account) else { return }
            item = current
        } catch is CancellationError {
            return
        } catch {
            guard canUse(account) else { return }
            itemError = "加载记忆详情失败：\(error.localizedDescription)"
        }
    }

    func loadVersions(for account: AccountSession, cursor: String? = nil) async {
        guard canUse(account), !isLoadingVersions else { return }
        isLoadingVersions = true
        versionsError = nil
        defer { isLoadingVersions = false }
        do {
            let page = try await account.readMemoryVersions(workspaceJid: workspaceJid, itemId: itemId, cursor: cursor)
            guard canUse(account) else { return }
            let combined = (cursor == nil ? [] : versions) + page.versions
            var seen = Set<Int>()
            versions = combined.filter { seen.insert($0.revision).inserted }
            nextCursor = page.nextCursor == cursor ? nil : page.nextCursor
        } catch is CancellationError {
            return
        } catch {
            guard canUse(account) else { return }
            versionsError = "加载记忆历史失败：\(error.localizedDescription)"
        }
    }

    private func canUse(_ account: AccountSession) -> Bool {
        account.id == accountID && !account.isClosed && account.taskScope.isActive
    }
}
