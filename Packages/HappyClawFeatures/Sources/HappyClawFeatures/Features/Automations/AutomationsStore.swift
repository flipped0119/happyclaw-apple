import Foundation
import Observation
import HappyClawKit

/// 账号内所有窗口共用自动化列表与运行账本。页面只持有本地搜索、选中项与确认状态。
@MainActor
@Observable
final class AutomationsStore {
    private let runLimit = 50

    private(set) var items: [AutomationItem] = []
    private(set) var runsByID: [String: [AutomationRunRecord]] = [:]
    @ObservationIgnored private var deletedIDs: Set<String> = []
    @ObservationIgnored private var runRevisions: [String: UInt64] = [:]

    func replaceItems(_ snapshot: [AutomationItem]) {
        var seen = Set<String>()
        items = snapshot.filter { !deletedIDs.contains($0.id) && seen.insert($0.id).inserted }
    }

    func seedRuns(_ snapshot: [String: [AutomationRunRecord]]) {
        runsByID = snapshot.filter { !deletedIDs.contains($0.key) }.mapValues { boundedRuns($0) }
    }

    func recordDeletion(id: String) {
        deletedIDs.insert(id)
        items.removeAll { $0.id == id }
        runsByID[id] = nil
        runRevisions[id] = nil
    }

    func runRevision(id: String) -> UInt64 { runRevisions[id, default: 0] }

    func recordRun(id: String, run: AutomationRunRecord) {
        guard !deletedIDs.contains(id) else { return }
        runRevisions[id, default: 0] &+= 1
        runsByID[id] = boundedRuns([run] + (runsByID[id] ?? []))
    }

    func applyFetchedRuns(_ fetched: [AutomationRunRecord], id: String, startedAt revision: UInt64) {
        guard items.contains(where: { $0.id == id }) else { return }
        // 请求期间若有实时事件或本地已读确认，以更新后的账本为先，REST 只补充缺失记录。
        let updated = runRevision(id: id) != revision ? (runsByID[id] ?? []) : []
        runsByID[id] = boundedRuns(updated + fetched)
    }

    func markRunsRead(id: String, runIDs: Set<String>, at timestamp: String) {
        guard !deletedIDs.contains(id), !runIDs.isEmpty, let current = runsByID[id] else { return }
        runRevisions[id, default: 0] &+= 1
        runsByID[id] = current.map { run in
            var value = run
            if runIDs.contains(run.id), value.readAt == nil { value.readAt = timestamp }
            return value
        }
    }

    func reset() {
        items = []
        runsByID = [:]
        deletedIDs = []
        runRevisions = [:]
    }

    private func boundedRuns(_ entries: [AutomationRunRecord]) -> [AutomationRunRecord] {
        var seen = Set<String>()
        var result: [AutomationRunRecord] = []
        for entry in entries where seen.insert(entry.id).inserted {
            result.append(entry)
            if result.count == runLimit { break }
        }
        return result
    }
}
