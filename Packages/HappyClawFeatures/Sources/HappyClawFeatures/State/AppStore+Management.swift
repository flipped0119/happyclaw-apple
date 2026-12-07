import Foundation
import HappyClawKit
import HappyClawCore

@MainActor
extension AppStore {
    public var canManageCapabilities: Bool { isDemoMode || (currentUser != nil && currentUser?.role != "guest") }
}
