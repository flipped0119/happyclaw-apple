import Foundation
import HappyClawKit
import HappyClawCore

@MainActor
extension AppStore {
    public var canManageCapabilities: Bool { currentUser != nil && currentUser?.role != "guest" }
}
