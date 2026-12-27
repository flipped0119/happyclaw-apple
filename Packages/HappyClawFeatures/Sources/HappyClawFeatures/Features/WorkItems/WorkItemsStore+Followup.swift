import Foundation
import HappyClawKit
import HappyClawSession

@MainActor
extension WorkItemsStore {
    @discardableResult
    func followupItem(
        id: String, message: String, steer: Bool = true, scope: AccountTaskScope,
        send: @MainActor (String, Bool) async throws -> WorkItemFollowupResponse,
        refreshDetail: (@MainActor () async throws -> WorkItemDetailPayload)? = nil,
        onDelivery: (@MainActor (WorkItemFollowupDelivery) -> Void)? = nil
    ) async -> RequestOutcome {
        guard scope.isActive else { return .notSent }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failed("跟进内容不能为空") }
        guard beginItemRequest(id) else { return .busy }
        defer { if !scope.isClosed { endItemRequest(id) } }

        do {
            let response = try await send(trimmed, steer)
            guard scope.isActive else { return .notSent }
            var item = response.item
            if response.delivery == .steered || response.delivery == .started {
                item.attention = nil
                if item.stage == "blocked" || item.stage == "answer" { item.stage = "working" }
                if item.lastReport == "blocked" { item.lastReport = "progress" }
            }
            merge(item)
            onDelivery?(response.delivery)

            // The POST has committed. A failed refresh must not invite a duplicate submission.
            if let refreshDetail, let detail = try? await refreshDetail(), scope.isActive {
                applyDetailPayload(detail, for: id)
            }
            return .succeeded
        } catch is CancellationError {
            return .notSent
        } catch {
            guard scope.isActive else { return .notSent }
            let message: String
            if let apiError = error as? HappyClawAPIError, HappyClawAPIClient.isWorkItemFollowupUnsupported(apiError) {
                message = HappyClawAPIClient.workItemFollowupUnsupportedMessage
            } else {
                message = error.localizedDescription
            }
            setDetailError(message, for: id)
            return .failed(message)
        }
    }
}
