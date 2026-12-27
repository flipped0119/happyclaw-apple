import Foundation
import HappyClawKit

public enum APNsServerStatusLoadOutcome: Sendable, Equatable {
    case available(APNsServerStatus)
    case unsupported
    case failed(String)
}

extension AccountSession {
    public func fetchAPNsServerStatus() async -> APNsServerStatusLoadOutcome {
        guard !isClosed, !Task.isCancelled, store.currentUser?.role != "guest",
              let client = apiClient else { return .unsupported }
        do {
            let status = try await client.getAPNsStatus()
            guard !isClosed, !Task.isCancelled, apiClient === client, let status else { return .unsupported }
            return .available(status)
        } catch is CancellationError {
            return .unsupported
        } catch {
            guard !Task.isCancelled, !isClosed, apiClient === client,
                  (error as? URLError)?.code != .cancelled else { return .unsupported }
            return .failed(error.localizedDescription)
        }
    }
}
