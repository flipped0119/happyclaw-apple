import Foundation
import Observation
import HappyClawKit
import HappyClawSession

/// 详情与历史分页只存在于打开该条记忆的页面，错误和加载状态不跨窗口共享。
/// 使用单调请求代际号防止晚到响应覆写最新状态，并在任务取消时静默收口。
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
    @ObservationIgnored private var itemGeneration: UInt64 = 0
    @ObservationIgnored private var versionsGeneration: UInt64 = 0
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var reloadTaskToken: UInt64 = 0
    @ObservationIgnored private var versionsTask: Task<Void, Never>?
    @ObservationIgnored private var versionsTaskToken: UInt64 = 0
    @ObservationIgnored private var needsFreshItemFetch = false
    @ObservationIgnored private var needsFreshVersionsFetch = false

    init(item: WorkspaceMemoryItem, workspaceJid: String, accountID: AccountSessionID) {
        self.item = item
        self.itemId = item.id
        self.workspaceJid = workspaceJid
        self.accountID = accountID
    }

    /// 离页或放弃当前加载时取消受管任务并推进代际号，使所有在途响应失效。
    /// 若离页时仍有在途请求，下次重新进入自动绕过旧在途 GET 合并，避免复用已取消代际的旧数据。
    func cancelPending() {
        if isLoadingItem || reloadTask != nil {
            needsFreshItemFetch = true
        }
        if isLoadingVersions || versionsTask != nil {
            needsFreshVersionsFetch = true
        }
        reloadTaskToken &+= 1
        reloadTask?.cancel()
        reloadTask = nil
        versionsTaskToken &+= 1
        versionsTask?.cancel()
        versionsTask = nil
        itemGeneration &+= 1
        versionsGeneration &+= 1
        isLoadingItem = false
        isLoadingVersions = false
    }

    func triggerReload(for account: AccountSession) {
        guard !isLoadingItem, reloadTask == nil, canUse(account) else { return }
        reloadTaskToken &+= 1
        let token = reloadTaskToken
        reloadTask = Task { [weak self] in
            defer {
                if let self, self.reloadTaskToken == token {
                    self.reloadTask = nil
                }
            }
            guard let self else { return }
            await self.reload(for: account, force: true)
        }
    }

    func triggerLoadMoreVersions(for account: AccountSession, cursor: String) {
        guard !isLoadingVersions, versionsTask == nil, canUse(account) else { return }
        versionsTaskToken &+= 1
        let token = versionsTaskToken
        versionsTask = Task { [weak self] in
            defer {
                if let self, self.versionsTaskToken == token {
                    self.versionsTask = nil
                }
            }
            guard let self else { return }
            await self.loadVersions(for: account, cursor: cursor)
        }
    }

    func reload(for account: AccountSession, force: Bool = false) async {
        guard !Task.isCancelled, canUse(account), (force || !isLoadingItem) else { return }
        let forceFresh = force || needsFreshItemFetch
        needsFreshItemFetch = false
        itemGeneration &+= 1
        let generation = itemGeneration
        isLoadingItem = true
        itemError = nil
        defer {
            if itemGeneration == generation {
                isLoadingItem = false
            }
        }
        do {
            let current = try await account.readMemoryDetail(workspaceJid: workspaceJid, itemId: itemId, forceFresh: forceFresh)
            guard !Task.isCancelled, itemGeneration == generation, canUse(account) else { return }
            item = current
        } catch is CancellationError {
            needsFreshItemFetch = true
            return
        } catch {
            if Task.isCancelled || Self.isCancellationError(error) {
                needsFreshItemFetch = true
                return
            }
            guard itemGeneration == generation, canUse(account) else { return }
            itemError = "加载记忆详情失败：\(error.localizedDescription)"
        }
    }

    func loadVersions(for account: AccountSession, cursor: String? = nil, force: Bool = false) async {
        guard !Task.isCancelled, canUse(account), (force || !isLoadingVersions) else { return }
        let forceFresh = force || needsFreshVersionsFetch
        needsFreshVersionsFetch = false
        versionsGeneration &+= 1
        let generation = versionsGeneration
        isLoadingVersions = true
        versionsError = nil
        defer {
            if versionsGeneration == generation {
                isLoadingVersions = false
            }
        }
        do {
            let page = try await account.readMemoryVersions(workspaceJid: workspaceJid, itemId: itemId, cursor: cursor, forceFresh: forceFresh)
            guard !Task.isCancelled, versionsGeneration == generation, canUse(account) else { return }
            let combined = (cursor == nil ? [] : versions) + page.versions
            var seen = Set<Int>()
            versions = combined.filter { seen.insert($0.revision).inserted }
            nextCursor = page.nextCursor == cursor ? nil : page.nextCursor
        } catch is CancellationError {
            needsFreshVersionsFetch = true
            return
        } catch {
            if Task.isCancelled || Self.isCancellationError(error) {
                needsFreshVersionsFetch = true
                return
            }
            guard versionsGeneration == generation, canUse(account) else { return }
            versionsError = "加载记忆历史失败：\(error.localizedDescription)"
        }
    }

    private func canUse(_ account: AccountSession) -> Bool {
        account.id == accountID && !account.isClosed && account.taskScope.isActive
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }
}
