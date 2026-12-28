#if canImport(ActivityKit) && canImport(UIKit)
import ActivityKit
import Foundation
import HappyClawCore
import HappyClawFeatures
import HappyClawKit
import HappyClawSession
import UIKit

@MainActor
final class HCActivityKitDriver: FleetActivityDriver {
    private typealias Island = Activity<HCFleetActivityAttributes>
    private weak var controller: LiveActivityController?
    private weak var scope: AccountTaskScope?
    private var observing: Set<String> = []

    var enabled: Bool { HCInfoPlistFlag.isLiveActivitiesBuildEnabled() && ActivityAuthorizationInfo().areActivitiesEnabled }
    var foreground: Bool { UIApplication.shared.applicationState == .active }
    var startToken: String? { Island.pushToStartToken.map(hex) }
    private var active: [Island] { Island.activities.filter { $0.activityState == .active || $0.activityState == .stale } }
    var activities: [HCFleetExistingActivity] { active.map(describe) }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    private func describe(_ island: Island) -> HCFleetExistingActivity {
        let attrs = island.attributes
        let state = island.content.state
        return .init(activityId: island.id, accountHash: attrs.accountHash, bindingTag: attrs.bindingTag,
                     fleetInstanceId: attrs.fleetInstanceId, privacyEpoch: attrs.privacyEpoch,
                     startAttemptId: attrs.startAttemptId, lastRev: state.rev, lastEventTs: state.eventTs,
                     isStale: island.activityState == .stale)
    }

    func observe(_ controller: LiveActivityController, scope: AccountTaskScope) {
        self.controller = controller
        self.scope = scope
        for island in active { watch(island) }
        scope.spawn { [weak self] in
            for await data in Island.pushToStartTokenUpdates {
                guard !Task.isCancelled, let self else { break }
                self.controller?.startTokenChanged(self.hex(data))
            }
        }
        scope.spawn { [weak self] in
            for await island in Island.activityUpdates {
                guard !Task.isCancelled else { break }
                self?.watch(island)
            }
        }
    }

    private func watch(_ island: Island) {
        let id = island.id
        guard let scope, observing.insert(id).inserted else { return }
        controller?.discovered(describe(island))
        if let token = island.pushToken { controller?.tokenChanged(id: id, token: hex(token)) }
        let updates = scope.spawn { [weak self] in
            for await data in island.pushTokenUpdates {
                guard !Task.isCancelled, let self else { break }
                self.controller?.tokenChanged(id: id, token: self.hex(data))
            }
        }
        scope.spawn { [weak self] in
            defer { updates.cancel() }
            for await state in island.activityStateUpdates {
                guard !Task.isCancelled else { break }
                if state == .ended || state == .dismissed {
                    self?.observing.remove(id)
                    self?.controller?.ended(id: id)
                    break
                }
            }
        }
    }

    func start(_ state: HCFleetState, gate: HCWidgetPrivacyGate) {
        guard foreground, enabled else { return }
        let attrs = HCFleetActivityAttributes(accountHash: gate.activeAccountHash, bindingTag: gate.activeSessionTag,
            fleetInstanceId: APNsIdentityHashing.sha256PrefixHex(UUID().uuidString, byteCount: 8),
            privacyEpoch: gate.minPrivacyEpoch)
        let fitted = HCFleetPayloadBudget.fitContentState(state)
        guard let data = try? HCFleetPayloadBudget.encodeCanonicalJSON(attrs),
              HCFleetPayloadBudget.validateLocalPayload(attributesJSONBytes: data.count, contentState: fitted),
              let island = try? Island.request(attributes: attrs,
                content: ActivityContent(state: fitted, staleDate: Date().addingTimeInterval(900)), pushType: .token)
        else { return }
        watch(island)
    }

    // Resolve by identifier outside MainActor so ActivityKit owns the non-Sendable handle.
    nonisolated private static func resolve(_ id: String) -> Island? {
        Island.activities.first { $0.id == id }
    }

    func update(_ id: String, state: HCFleetState) async {
        guard !Task.isCancelled, let island = Self.resolve(id), island.activityState == .active || island.activityState == .stale else { return }
        await island.update(ActivityContent(state: HCFleetPayloadBudget.fitContentState(state),
                                            staleDate: Date().addingTimeInterval(900)))
    }

    func end(_ id: String) async {
        guard let island = Self.resolve(id) else { return }
        await island.end(ActivityContent(state: island.content.state.redactedCopy(), staleDate: nil),
                         dismissalPolicy: .immediate)
        controller?.ended(id: id)
    }
}
#endif
