import Foundation
import SwiftUI
import Testing
@testable import HappyClawChatUI
import HappyClawCore
import HappyClawKit

struct WorkItemReportCardRegressionTests {
    private func report() throws -> ChatMessage {
        let json = """
        {
            "id": "server-28", "chat_jid": "chat", "sender": "worker",
            "content": "## Results", "source_kind": "work_item_input",
            "is_from_me": false, "client_message_id": "shared"
        }
        """
        return try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
    }

    @Test func decodesOnlyWorkItemInputsAsReports() throws {
        let message = try report()
        #expect(message.isWorkItemInputReport)
        #expect(!message.isFromMe)
        #expect(!message.isSystemMessage)
        for kind in [nil, "automation_prompt", "sdk_final"] as [String?] {
            let other = message.with { $0.sourceKind = kind }
            #expect(!other.isWorkItemInputReport)
        }
    }

    @Test func serverIdentityOverridesClientAndPendingHints() throws {
        let message = try report()
        #expect(message.clientMessageId == "shared")
        #expect(message.sendKey == message.id)
        #expect(!message.isOptimistic)
        let user = message.with {
            $0.id = "user"
            $0.sourceKind = nil
        }
        let second = message.with {
            $0.id = "pending-29"
            $0.deliveryStatus = "sending"
        }
        let failed = message.with { $0.deliveryStatus = "failed" }
        #expect(!second.isOptimistic)
        #expect(!failed.isOptimistic)
        let rows = ChatRowKeys.keyed([message, user, second])
        #expect(rows.map(\.id) == ["server-28", "client:shared", "pending-29"])
    }

    @MainActor
    @Test func disclosureSurvivesRecreationAndStaysScoped() {
        let store = ChatRowUIStateStore()
        let part = HCWorkItemReportCardPolicy.statePartKey
        let rowA = ChatRowUIStateStore.binding(store, scope: "rowA", part: part, fallback: .constant(false))
        #expect(!rowA.wrappedValue)
        #expect(store.count == 0)
        rowA.wrappedValue = true
        let recreated = ChatRowUIStateStore.binding(store, scope: "rowA", part: part, fallback: .constant(false))
        let rowB = ChatRowUIStateStore.binding(store, scope: "rowB", part: part, fallback: .constant(false))
        #expect(recreated.wrappedValue)
        #expect(!rowB.wrappedValue)
        #expect(store.count == 1)
        recreated.wrappedValue = false
        #expect(!rowA.wrappedValue)
    }

    @MainActor
    @Test func missingStoreOrScopeUsesLocalState() {
        let store = ChatRowUIStateStore()
        var local = false
        let fallback = Binding(get: { local }, set: { local = $0 })
        let part = HCWorkItemReportCardPolicy.statePartKey
        let noStore = ChatRowUIStateStore.binding(nil, scope: "rowA", part: part, fallback: fallback)
        noStore.wrappedValue = true
        #expect(local)
        let noScope = ChatRowUIStateStore.binding(store, scope: nil, part: part, fallback: fallback)
        #expect(noScope.wrappedValue)
        noScope.wrappedValue = false
        #expect(!local)
        #expect(store.count == 0)
    }

    @Test func longReportRemainsOneRowWithFoldedEstimate() throws {
        let message = try report().with {
            $0.content = "<work_report title='Results'/>\r\n" + String(repeating: "result\r\n", count: 2_000)
        }
        #expect(!ChatCollectionLayoutInput.splitsIntoParts(message))
        func height(_ message: ChatMessage) -> CGFloat {
            let row = ChatTableRow(id: message.id, kind: .message(message, ChatMessageRowState()))
            return ChatRowHeightCache.estimate(for: row, width: 480)
        }
        let raw = message.with { $0.sourceKind = nil }
        let folded = height(message)
        #expect(folded == 56 + 10 * 21 + ChatTableRow.rowSpacing)
        #expect(folded < height(raw))
        let singleLine = message.with { $0.content = String(repeating: "x", count: 50_000) }
        let preview = singleLine.with { $0.content = String(repeating: "x", count: 600) }
        #expect(height(singleLine) == height(preview))
    }
}
