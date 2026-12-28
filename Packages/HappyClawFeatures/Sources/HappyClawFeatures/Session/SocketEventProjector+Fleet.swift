import Foundation
import HappyClawCore
import HappyClawKit

/// Optional sub-protocol of `AccountSessionLiveActivityHook` allowing the iOS `LiveActivityCoordinator`
/// to directly consume directed WebSocket `fleet_snapshot` frames without coupling `HappyClawFeatures`
/// to `ActivityKit`.
@MainActor
public protocol AccountSessionFleetFrameConsuming: AccountSessionLiveActivityHook {
    func handleFleetSnapshotFrame(_ frame: FleetSnapshotWireFrame) async
}

@MainActor
extension SocketEventProjector {
    /// Consumes a directed per-device `fleet_snapshot` WebSocket frame (RFC-0002 §2.5 / §3.3).
    /// - Rejects frames whose `bindingTag` does not match the current bound device identity.
    /// - Feeds `globalHidePreview` into `APNsDevicePolicyCoordinator` (tightening advances
    ///   `globalPrivacyRequestEpoch`, invalidates stale in-flight `false` responses, and tightens
    ///   the local privacy gate + Live Activity immediately).
    /// - Advances Activity-domain freshness without faking Status-domain freshness.
    /// - Forwards the frame to `AccountSession.liveActivityCoordinator`.
    func applyFleetSnapshotFrame(_ frame: FleetSnapshotWireFrame) {
        guard let session = store.accountSession, !session.isClosed else { return }

        if let policyCoordinator = session.devicePolicyCoordinator as? APNsDevicePolicyCoordinator {
            guard let expectedBindingTag = policyCoordinator.currentBindingIdentity?.bindingTag,
                  !expectedBindingTag.isEmpty,
                  expectedBindingTag == frame.bindingTag else {
                return
            }
            policyCoordinator.handleWebSocketGlobalHidePreview(frame.globalHidePreview)
            _ = policyCoordinator.admitLiveActivityInstanceIfEligible(
                fleetInstanceId: frame.fleetInstanceId,
                createdPrivacyEpoch: frame.createdPrivacyEpoch,
                contentRedacted: frame.contentState.redacted
            )
        }

        SystemIntegrationCoordinator.noteActivityFreshness(for: store, at: store.now())

        guard let liveActivityHook = session.liveActivityCoordinator else { return }
        if let frameConsumer = liveActivityHook as? any AccountSessionFleetFrameConsuming {
            session.taskScope.spawnKeyed("fleet.ws.snapshot") {
                await frameConsumer.handleFleetSnapshotFrame(frame)
            }
        } else {
            session.taskScope.spawnKeyed("fleet.ws.signal") {
                await liveActivityHook.handleFleetSignal(
                    reason: "ws_fleet_snapshot:\(frame.fleetInstanceId):\(frame.rev)"
                )
            }
        }
    }
}
