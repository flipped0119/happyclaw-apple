#if DEBUG
import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
@testable import HappyClawFeatures
import HappyClawKit
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#endif

private final class SessionFilterCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Session list status filter, counts, pinned section and preview", .serialized)
@MainActor
struct SessionStatusFilterTests {
    private nonisolated static let workspaceJid = "web:filter-main"
    private static let fixedNow = Date(timeIntervalSince1970: 1_796_774_400) // 2026-12-09 00:00:00Z
    private static var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func makeStore(sessionCount: Int = 240) throws -> (AppStore, UserDefaults, String) {
        let suite = "io.happyclaw.session-filter.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let store = AppStore(
            keychain: SessionFilterCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        let ws = WorkspaceGroup(jid: Self.workspaceJid, name: "主工作区", folder: "main", isHome: true)
        store.workspaces = [ws]
        let formatter = ISO8601DateFormatter()
        let sessions: [SessionInfo] = (0..<sessionCount).map { index in
            let ts = Self.fixedNow.addingTimeInterval(-Double(index) * 900)
            let iso = formatter.string(from: ts)
            return SessionInfo(
                id: String(format: "s-%03d", index),
                name: "会话 \(index)",
                kind: "conversation",
                createdAt: iso,
                lastActiveAt: iso,
                lastMessagePreview: "一段长摘要 \(index)"
            )
        }
        store.sessionsByWorkspace = [Self.workspaceJid: sessions]
        return (store, defaults, suite)
    }

    private func rows(_ model: SessionFeedModel) -> [SessionRowViewState] {
        model.renderedSections.flatMap(\.entries).compactMap { entry in
            if case .row(let state) = entry { return state }
            return nil
        }
    }

    private func key(_ id: String) -> String {
        SessionAddress.runtimeJid(workspaceJid: Self.workspaceJid, sessionId: id)
    }

    @Test("Category maps every trailing status and unread rows")
    func categoryMapping() {
        #expect(SessionStatusFilter.category(status: .running, isUnread: false) == .running)
        #expect(SessionStatusFilter.category(status: .stopping, isUnread: true) == .running)
        #expect(SessionStatusFilter.category(status: .waitingAnswer, isUnread: false) == .waiting)
        #expect(SessionStatusFilter.category(status: .usageLimitWait, isUnread: false) == .waiting)
        #expect(SessionStatusFilter.category(status: .failed, isUnread: true) == .failed)
        #expect(SessionStatusFilter.category(status: nil, isUnread: true) == .unreadDone)
        #expect(SessionStatusFilter.category(status: nil, isUnread: false) == nil)
    }

    @Test("Counts cover the scope; a filter keeps only matching rows and drops automation groups")
    func filterAndCounts() throws {
        let (store, defaults, suite) = try makeStore(sessionCount: 12)
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        store.runnerStates[key("s-001")] = "running"
        store.runnerStates[key("s-002")] = "running"
        store.sharedData.systemRunFailures[key("s-003")] = true
        store.usageLimitWaits[key("s-004")] = UsageLimitWait(chatJid: key("s-004"), resumeAt: nil)
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)

        #expect(model.statusCounts[.all] == 12)
        #expect(model.statusCounts[.running] == 2)
        #expect(model.statusCounts[.failed] == 1)
        #expect(model.statusCounts[.waiting] == 1)

        model.statusFilter = .running
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        #expect(Set(rows(model).map(\.sessionId)) == ["s-001", "s-002"])
        #expect(model.renderedSections.flatMap(\.entries).allSatisfy { entry in
            if case .row = entry { return true }
            return false
        })
        // Counts stay scope-wide while filtered so the other chips keep their numbers.
        #expect(model.statusCounts[.all] == 12)

        model.statusFilter = .unreadDone
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        #expect(rows(model).isEmpty)

        model.statusFilter = .all
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        #expect(rows(model).count == 12)
    }

    @Test("Preview uses the first non-empty line; section rowCount ignores automation groups")
    func previewAndRowCount() throws {
        let (store, defaults, suite) = try makeStore(sessionCount: 3)
        defer { defaults.removePersistentDomain(forName: suite) }
        var sessions = try #require(store.sessionsByWorkspace[Self.workspaceJid])
        let original = sessions[0]
        sessions[0] = SessionInfo(
            id: original.id,
            name: original.name,
            kind: "conversation",
            createdAt: original.createdAt,
            lastActiveAt: original.lastActiveAt,
            lastMessagePreview: "\n  \n  第一行内容  \n第二行"
        )
        store.sessionsByWorkspace[Self.workspaceJid] = sessions
        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model.sync(now: Self.fixedNow, calendar: Self.utcCalendar)
        let first = try #require(rows(model).first { $0.sessionId == "s-000" })
        #expect(first.preview == "第一行内容")
        let renderedRows: Int = model.renderedSections.map(\.rowCount).reduce(0, +)
        #expect(renderedRows == 3)
    }

    @Test("Row status maps onto the semantic run-status tokens")
    func statusTokens() {
        #expect(SessionStatusDot.Kind.runStatus(for: .running) == .running)
        #expect(SessionStatusDot.Kind.runStatus(for: .stopping) == .running)
        #expect(SessionStatusDot.Kind.runStatus(for: .waitingAnswer) == .waiting)
        #expect(SessionStatusDot.Kind.runStatus(for: .usageLimitWait) == .waiting)
        #expect(SessionStatusDot.Kind.runStatus(for: .failed) == .failed)
        #expect(SessionStatusDot.Kind.unreadDone.runStatus == .done)
        #expect(SessionStatusDot.Kind.idle.runStatus == nil)
    }
}
#endif
