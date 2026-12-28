import Foundation
import HappyClawKit
import Testing
@testable import HappyClawCore

@Suite("RFC-0002 Fleet State, Golden Fixtures, Budget, Lifecycle & RefreshOutcome")
struct HCFleetStateAndBudgetTests {
    private struct GoldenBundle: Decodable {
        struct HashVector: Decodable {
            let normalizedServerURL: String?
            let userId: String?
            let bindingId: String?
            let expected: String
        }
        struct CanonicalEntry: Decodable {
            let expectedBytes: Int
            let canonicalJSON: String
        }
        struct Vectors: Decodable {
            let accountHash: HashVector
            let bindingTag: HashVector
            let attributesEpoch1: CanonicalEntry
            let attributesEpochMax: CanonicalEntry
        }
        let schemaVersion: Int
        let vectors: Vectors
        let fixtures: [String: CanonicalEntry]
    }

    private func loadGoldenBundle() throws -> GoldenBundle {
        let url = try #require(
            Bundle.module.url(forResource: "apns-fleet-golden", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "apns-fleet-golden", withExtension: "json")
        )
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(GoldenBundle.self, from: data)
    }

    @Test("All 6 canonical Golden Fixtures match exact RFC-0002 byte sizes and round-trip identically")
    func goldenFixturesExactBytesAndRoundTrip() throws {
        let bundle = try loadGoldenBundle()
        #expect(bundle.schemaVersion == 2)

        // 1. Canonical hash vectors
        #expect(
            APNsIdentityHashing.accountHash(
                normalizedServerURL: try #require(bundle.vectors.accountHash.normalizedServerURL),
                userId: try #require(bundle.vectors.accountHash.userId)
            ) == bundle.vectors.accountHash.expected
        )
        #expect(bundle.vectors.accountHash.expected == "096ef27f70ecc78e")
        #expect(
            APNsIdentityHashing.bindingTag(for: try #require(bundle.vectors.bindingTag.bindingId))
                == bundle.vectors.bindingTag.expected
        )
        #expect(bundle.vectors.bindingTag.expected == "cf4c4732fd3b8f8a")

        // 2. Attributes exact byte lengths (152 B and 160 B)
        #expect(bundle.vectors.attributesEpoch1.expectedBytes == 152)
        #expect(bundle.vectors.attributesEpoch1.canonicalJSON.utf8.count == 152)
        #expect(bundle.vectors.attributesEpochMax.expectedBytes == 160)
        #expect(bundle.vectors.attributesEpochMax.canonicalJSON.utf8.count == 160)

        // 3. All 6 full APNs envelopes match exact RFC-0002 byte counts
        let expectedMap: [String: Int] = [
            "start.json": 795,
            "update.json": 500,
            "end.json": 221,
            "redacted-start.json": 513,
            "redacted-update.json": 220,
            "max-budget-start.json": 3479,
        ]
        for (name, expectedBytes) in expectedMap {
            let entry = try #require(bundle.fixtures[name], "Missing fixture \(name)")
            #expect(entry.expectedBytes == expectedBytes)
            let rawData = Data(entry.canonicalJSON.utf8)
            #expect(rawData.count == expectedBytes, "Raw byte mismatch for \(name)")

            // Extract aps.content-state, decode to both HCFleetWireState and HCFleetState, and re-encode canonically.
            let root = try #require(try JSONSerialization.jsonObject(with: rawData) as? [String: Any])
            let aps = try #require(root["aps"] as? [String: Any])
            let contentStateObj = try #require(aps["content-state"])
            let stateBytes = try JSONSerialization.data(
                withJSONObject: contentStateObj,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )

            let wireState = try JSONDecoder().decode(HCFleetWireState.self, from: stateBytes)
            let coreState = try JSONDecoder().decode(HCFleetState.self, from: stateBytes)
            #expect(HCFleetState(wire: wireState) == coreState)

            let reencodedCore = try HCFleetPayloadBudget.encodeCanonicalJSON(coreState)
            let reencodedWire = try HCFleetPayloadBudget.encodeCanonicalJSON(coreState.toWire())
            #expect(reencodedCore == stateBytes, "Canonical core re-encode mismatch for \(name)")
            #expect(reencodedWire == stateBytes, "Canonical wire re-encode mismatch for \(name)")
            #expect(reencodedCore.count <= HCFleetPayloadBudget.maxEncodedPayloadBytes)

            if name == "max-budget-start.json" {
                #expect(stateBytes.count == 3_072)
                #expect(coreState.rev == 9_007_199_254_740_991)
                #expect(coreState.eventTs == 4_102_444_800)
                #expect(coreState.needsYou == 9_999)
                #expect(HCFleetPayloadBudget.validateLocalPayload(attributesJSONBytes: 152, contentState: coreState))
            }
        }
    }

    @Test("HCFleetState fails closed on missing redacted, v > 2, invalid progress, and untrusted deepLink")
    func fleetStateFailClosedDecoding() throws {
        // Missing / null / non-bool redacted defaults to true.
        for raw in [
            #"{"v":2,"rev":1,"eventTs":100,"working":1,"items":[]}"#,
            #"{"v":2,"rev":1,"eventTs":100,"redacted":null,"working":1,"items":[]}"#,
            #"{"v":2,"rev":1,"eventTs":100,"redacted":"false","working":1,"items":[]}"#,
        ] {
            let decoded = try JSONDecoder().decode(HCFleetState.self, from: Data(raw.utf8))
            #expect(decoded.redacted == true)
        }

        // Unknown future version v > 2 strips plaintext items.
        let futureJSON = """
        {"v":3,"rev":10,"eventTs":1000,"needsYou":1,"working":2,"failed":0,"done":0,"redacted":false,"items":[{"id":"1","kind":"working","title":"Secret"}]}
        """
        let future = try JSONDecoder().decode(HCFleetState.self, from: Data(futureJSON.utf8))
        #expect(future.isUnsupportedFutureVersion)
        #expect(future.effectiveRedacted)
        #expect(future.items.isEmpty)

        // Invalid progress (total <= 0) becomes nil; untrusted deepLink falls back to happyclaw://pending; unknown kind becomes .unknown.
        let edgeJSON = """
        {"v":2,"rev":2,"eventTs":1000,"working":1,"redacted":false,"items":[{"id":"x","kind":"brand_new","title":"Task","deepLink":"javascript:alert(1)","progress":{"done":1,"total":0}}]}
        """
        let edge = try JSONDecoder().decode(HCFleetState.self, from: Data(edgeJSON.utf8))
        let item = try #require(edge.items.first)
        #expect(item.kind == .unknown)
        #expect(item.progress == nil)
        #expect(item.deepLink == HCFleetItem.fallbackDeepLink)
    }

    @Test("Grapheme-safe CJK/ZWJ truncation and 5-stage progressive budget trimming")
    func graphemeTruncationAndFiveStageTrimming() {
        // ZWJ family emoji is 1 grapheme cluster (25 UTF-8 bytes) and must never be split mid-sequence.
        let family = "👨‍👩‍👧‍👦"
        #expect(HCFleetPayloadBudget.truncateGraphemeClusters(family, maxCharacters: 1, maxUTF8Bytes: 10).isEmpty)
        #expect(HCFleetPayloadBudget.truncateGraphemeClusters(family, maxCharacters: 1, maxUTF8Bytes: 32) == family)
        #expect(HCFleetPayloadBudget.truncateGraphemeClusters("中文测试标题", maxCharacters: 10, maxUTF8Bytes: 9) == "中文测")

        // Build oversized 4-item state and force progressive trimming under tight budget.
        let sources = (0..<4).map { idx in
            HCFleetSourceItem(
                id: "workflow:very-long-workspace-identifier:\(idx):" + String(repeating: "x", count: 80),
                kind: idx == 0 ? .approval : .working,
                title: "项目构建与发布流水线阶段验证任务 \(idx) 详细标题内容",
                place: "happyclaw-apple-workspace-\(idx)",
                detail: "正在执行高密度回归与签名校验任务 \(idx) 的全部测试用例",
                workflowPhase: "VerifyStage-\(idx)",
                since: 1_766_880_000 + Int64(idx),
                deepLink: "happyclaw://session?workspace=ws\(idx)&id=sess\(idx)",
                isBackground: true,
                progress: HCFleetProgress(done: idx, total: 5)
            )
        }
        let full = HCFleetSnapshotBuilder.build(sources: sources, rev: 9, eventTs: 1_766_880_100, redacted: false)
        #expect(HCFleetPayloadBudget.encodedByteCount(full) <= HCFleetPayloadBudget.maxEncodedPayloadBytes)

        // Tight budget triggers stage 1-5 trimming while preserving aggregate counts.
        let tight = HCFleetPayloadBudget.fitContentState(full, maxBytes: 420)
        #expect(HCFleetPayloadBudget.encodedByteCount(tight) <= 420)
        #expect(tight.needsYou == 1 && tight.working == 3)

        // Redacted builder strips all sensitive metadata and emits at most 2 generic items when requested.
        let redacted = HCFleetSnapshotBuilder.build(
            sources: sources,
            rev: 10,
            eventTs: 1_766_880_200,
            redacted: true,
            includeRedactedPlaceholderItems: true
        )
        #expect(redacted.redacted == true)
        #expect(redacted.items.count == 2)
        #expect(redacted.items.map(\.id) == ["r:0", "r:1"])
        #expect(redacted.items.allSatisfy { $0.place == nil && $0.detail == nil && $0.workflowPhase == nil && $0.deepLink == "happyclaw://pending" })
    }

    @Test("HCFleetLifecyclePlanner enforces monotonicity, collapses duplicates/foreign islands, and preserves transient disconnects")
    func lifecyclePlannerMonotonicityAndConvergence() {
        #expect(HCFleetLifecyclePlanner.shouldApplyIncoming(
            currentInstanceId: "inst-1", currentRev: 5, currentEventTs: 1000,
            incomingInstanceId: "inst-1", incomingRev: 6, incomingEventTs: 1000
        ))
        // Reject regressed rev or regressed eventTs on same instance.
        #expect(!HCFleetLifecyclePlanner.shouldApplyIncoming(
            currentInstanceId: "inst-1", currentRev: 5, currentEventTs: 1000,
            incomingInstanceId: "inst-1", incomingRev: 5, incomingEventTs: 1001
        ))
        #expect(!HCFleetLifecyclePlanner.shouldApplyIncoming(
            currentInstanceId: "inst-1", currentRev: 5, currentEventTs: 1000,
            incomingInstanceId: "inst-1", incomingRev: 6, incomingEventTs: 999
        ))

        let primary = HCFleetExistingActivity(
            activityId: "act-primary", accountHash: "acc1", bindingTag: "bind1",
            fleetInstanceId: "inst-1", privacyEpoch: 3, lastRev: 5, lastEventTs: 1000
        )
        let duplicate = HCFleetExistingActivity(
            activityId: "act-dup", accountHash: "acc1", bindingTag: "bind1",
            fleetInstanceId: "inst-1", privacyEpoch: 3, lastRev: 4, lastEventTs: 995
        )
        let foreignOldEpoch = HCFleetExistingActivity(
            activityId: "act-old-epoch", accountHash: "acc1", bindingTag: "bind1",
            fleetInstanceId: "inst-0", privacyEpoch: 2, lastRev: 2, lastEventTs: 900
        )
        let desired = HCFleetState(rev: 6, eventTs: 1010, working: 1, redacted: false)

        let plan = HCFleetLifecyclePlanner.plan(
            existingActivities: [duplicate, primary, foreignOldEpoch],
            expectedAccountHash: "acc1",
            expectedBindingTag: "bind1",
            minAllowedPrivacyEpoch: 3,
            authoritativeInstanceId: "inst-1",
            authoritativeState: .active,
            desiredContentState: desired,
            isLiveActivityEnabled: true,
            isForeground: true,
            isTransientlyDisconnected: false
        )
        #expect(plan.primaryActivityId == "act-primary")
        #expect(plan.duplicateActivityIdsToEnd == ["act-dup"])
        #expect(plan.foreignActivityIdsToEnd == ["act-old-epoch"])
        #expect(plan.actions.contains(.update(activityId: "act-primary", state: desired)))

        // Transient disconnect preserves primary island instead of tearing it down.
        let disconnectedPlan = HCFleetLifecyclePlanner.plan(
            existingActivities: [primary],
            expectedAccountHash: "acc1",
            expectedBindingTag: "bind1",
            minAllowedPrivacyEpoch: 3,
            authoritativeInstanceId: "inst-1",
            authoritativeState: .active,
            desiredContentState: HCFleetState(rev: 7, eventTs: 1020, working: 0, redacted: false),
            isLiveActivityEnabled: true,
            isForeground: true,
            isTransientlyDisconnected: true
        )
        #expect(disconnectedPlan.primaryActivityId == "act-primary")
        #expect(disconnectedPlan.actions == [.noOp(reason: "preserve_during_transient_disconnect")])
    }

    @Test("HCCoalescedRefresh.runWithOutcome shares real outcomes across coalesced waiters and never fakes freshness on partialFailure")
    @MainActor
    func coalescedRefreshExplicitOutcomes() async {
        let refresh = HCCoalescedRefresh()
        var callCount = 0

        // 1. Concurrent waiters receive `.coalescedFresh` while initiator receives `.fetchedFresh`.
        var continuation: CheckedContinuation<HCRefreshOutcome, Never>?
        let firstTask = Task { @MainActor in
            await refresh.runWithOutcome(key: "inbox", ttl: 60) {
                callCount += 1
                return await withCheckedContinuation { cont in
                    continuation = cont
                }
            }
        }
        // Yield until firstTask installs its in-flight task.
        await Task.yield()
        let secondTask = Task { @MainActor in
            await refresh.runWithOutcome(key: "inbox", ttl: 60) {
                callCount += 1
                return .fetchedFresh
            }
        }
        await Task.yield()
        continuation?.resume(returning: .fetchedFresh)

        let firstOutcome = await firstTask.value
        let secondOutcome = await secondTask.value
        #expect(callCount == 1)
        #expect(firstOutcome == .fetchedFresh)
        #expect(secondOutcome == .coalescedFresh)
        #expect(firstOutcome.isFreshSuccess && secondOutcome.isFreshSuccess)

        // 2. Subsequent call within TTL returns `.reusedCache` without running operation.
        let cachedOutcome = await refresh.runWithOutcome(key: "inbox", ttl: 60) {
            callCount += 1
            return .fetchedFresh
        }
        #expect(cachedOutcome == .reusedCache)
        #expect(callCount == 1)

        // 3. `.partialFailure` does NOT mark domain fresh and propagates identically to coalesced waiters.
        refresh.invalidate("inbox")
        var failCont: CheckedContinuation<HCRefreshOutcome, Never>?
        let failFirst = Task { @MainActor in
            await refresh.runWithOutcome(key: "inbox", ttl: 60) {
                callCount += 1
                return await withCheckedContinuation { cont in
                    failCont = cont
                }
            }
        }
        await Task.yield()
        let failWaiter = Task { @MainActor in
            await refresh.runWithOutcome(key: "inbox", ttl: 60) {
                callCount += 1
                return .fetchedFresh
            }
        }
        await Task.yield()
        failCont?.resume(returning: .partialFailure)

        #expect(await failFirst.value == .partialFailure)
        #expect(await failWaiter.value == .partialFailure)
        #expect(!refresh.isFresh("inbox", ttl: 60))
    }

    @Test("HCCoalescedRefresh records lastSucceededAt using injected clock instead of wall-clock Date()")
    @MainActor
    func coalescedRefreshUsesInjectedClockForCooldown() async {
        let refresh = HCCoalescedRefresh()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var calls = 0

        let first = await refresh.runWithOutcome(key: "status", ttl: 30, now: t0) {
            calls += 1
            return .fetchedFresh
        }
        #expect(first == .fetchedFresh)
        #expect(calls == 1)

        // 10s later on the injected clock (still years before real wall clock): must reuse cache.
        let withinTTL = await refresh.runWithOutcome(key: "status", ttl: 30, now: t0.addingTimeInterval(10)) {
            calls += 1
            return .fetchedFresh
        }
        #expect(withinTTL == .reusedCache)
        #expect(calls == 1)
        #expect(refresh.isFresh("status", ttl: 30, now: t0.addingTimeInterval(10)))

        // 31s later on the injected clock: expired -> fetches fresh again.
        let expired = await refresh.runWithOutcome(key: "status", ttl: 30, now: t0.addingTimeInterval(31)) {
            calls += 1
            return .fetchedFresh
        }
        #expect(expired == .fetchedFresh)
        #expect(calls == 2)
    }

    @Test("HCFleetLifecyclePlanner emits strictly monotonic rev and eventTs on foreign, duplicate, disabled, and idle ends")
    func lifecyclePlannerEndStatesAreStrictlyMonotonicAgainstIdleZeroTimestamp() {
        let idleZero = HCFleetState(rev: 0, eventTs: 0, redacted: false)
        let foreign = HCFleetExistingActivity(
            activityId: "act-foreign",
            accountHash: "other-account",
            bindingTag: "other-binding",
            fleetInstanceId: "inst-foreign",
            privacyEpoch: 1,
            startAttemptId: "attempt-1",
            lastRev: 12,
            lastEventTs: 1_766_880_500,
            isStale: false
        )
        let primary = HCFleetExistingActivity(
            activityId: "act-primary",
            accountHash: "acc-1",
            bindingTag: "bind-1",
            fleetInstanceId: "inst-1",
            privacyEpoch: 2,
            startAttemptId: "attempt-1",
            lastRev: 9,
            lastEventTs: 1_766_880_400,
            isStale: false
        )
        let duplicate = HCFleetExistingActivity(
            activityId: "act-dup",
            accountHash: "acc-1",
            bindingTag: "bind-1",
            fleetInstanceId: "inst-1",
            privacyEpoch: 2,
            startAttemptId: "attempt-1",
            lastRev: 7,
            lastEventTs: 1_766_880_300,
            isStale: false
        )

        let planDisabled = HCFleetLifecyclePlanner.plan(
            existingActivities: [foreign, primary, duplicate],
            expectedAccountHash: "acc-1",
            expectedBindingTag: "bind-1",
            minAllowedPrivacyEpoch: 2,
            authoritativeInstanceId: "inst-1",
            authoritativeState: .idle,
            desiredContentState: idleZero,
            isLiveActivityEnabled: false,
            isForeground: true,
            isTransientlyDisconnected: false
        )
        let endedById: [String: HCFleetState] = Dictionary(
            planDisabled.actions.compactMap { action in
                if case let .end(id, state, _) = action { return (id, state) }
                return nil
            },
            uniquingKeysWith: { _, latest in latest }
        )
        #expect(endedById.count == 3)
        #expect(endedById["act-foreign"]?.rev == 13)
        #expect(endedById["act-foreign"]?.eventTs == 1_766_880_501)
        #expect(endedById["act-dup"]?.rev == 8)
        #expect(endedById["act-dup"]?.eventTs == 1_766_880_301)
        #expect(endedById["act-primary"]?.rev == 10)
        #expect(endedById["act-primary"]?.eventTs == 1_766_880_401)
    }

    @Test("shouldRevokeInstanceOnEnd does NOT revoke surviving active authoritative fleetInstanceId when ending a duplicate activity")
    func shouldRevokeInstanceOnEndPreservesSurvivingAuthoritativeInstance() {
        // Non-primary duplicate activity for the still-active, epoch-valid authoritative instance F1: MUST NOT revoke F1.
        #expect(!HCFleetLifecyclePlanner.shouldRevokeInstanceOnEnd(
            endedFleetInstanceId: "F1",
            authoritativeInstanceId: "F1",
            authoritativeState: .active,
            authoritativeCreatedPrivacyEpoch: 3,
            minAllowedPrivacyEpoch: 3,
            isLiveActivityEnabled: true
        ))

        // Obsolete/different instance F0 while F1 is authoritative: MUST revoke F0.
        #expect(HCFleetLifecyclePlanner.shouldRevokeInstanceOnEnd(
            endedFleetInstanceId: "F0",
            authoritativeInstanceId: "F1",
            authoritativeState: .active,
            authoritativeCreatedPrivacyEpoch: 3,
            minAllowedPrivacyEpoch: 3,
            isLiveActivityEnabled: true
        ))

        // Authoritative instance F1 is now ended/ending/idle: MUST revoke F1.
        #expect(HCFleetLifecyclePlanner.shouldRevokeInstanceOnEnd(
            endedFleetInstanceId: "F1",
            authoritativeInstanceId: "F1",
            authoritativeState: .ended,
            authoritativeCreatedPrivacyEpoch: 3,
            minAllowedPrivacyEpoch: 3,
            isLiveActivityEnabled: true
        ))

        // Authoritative instance F1 has epoch below minAllowedPrivacyEpoch: MUST revoke F1.
        #expect(HCFleetLifecyclePlanner.shouldRevokeInstanceOnEnd(
            endedFleetInstanceId: "F1",
            authoritativeInstanceId: "F1",
            authoritativeState: .active,
            authoritativeCreatedPrivacyEpoch: 2,
            minAllowedPrivacyEpoch: 3,
            isLiveActivityEnabled: true
        ))

        // Feature disabled: MUST revoke F1.
        #expect(HCFleetLifecyclePlanner.shouldRevokeInstanceOnEnd(
            endedFleetInstanceId: "F1",
            authoritativeInstanceId: "F1",
            authoritativeState: .active,
            authoritativeCreatedPrivacyEpoch: 3,
            minAllowedPrivacyEpoch: 3,
            isLiveActivityEnabled: false
        ))
    }

    @Test("resolveActivityFinishedHandling keeps surviving primary un-revoked and suppresses userDismissed on duplicate collapse")
    func resolveActivityFinishedHandlingProtectsSurvivingPrimaryOnDuplicateEndOrDismissal() {
        let primary = HCFleetExistingActivity(
            activityId: "A1", accountHash: "acc", bindingTag: "tag",
            fleetInstanceId: "F1", privacyEpoch: 2, startAttemptId: "s1",
            lastRev: 5, lastEventTs: 1_766_880_100, isStale: false
        )

        // Duplicate A2 ends or is swiped away while primary A1 owns F1 -> must NOT revoke F1 or report userDismissed.
        let dupEnded = HCFleetLifecyclePlanner.resolveActivityFinishedHandling(
            finishedActivityId: "A2", finishedFleetInstanceId: "F1",
            primaryActivityId: "A1", currentFleetInstanceId: "F1",
            survivingActivities: [primary], dismissedByUser: false
        )
        #expect(!dupEnded.shouldRevokeInstance && !dupEnded.reportUserDismissed)

        let dupDismissed = HCFleetLifecyclePlanner.resolveActivityFinishedHandling(
            finishedActivityId: "A2", finishedFleetInstanceId: "F1",
            primaryActivityId: "A1", currentFleetInstanceId: "F1",
            survivingActivities: [primary], dismissedByUser: true
        )
        #expect(!dupDismissed.shouldRevokeInstance && !dupDismissed.reportUserDismissed)

        // Even if primaryActivityId is nil, another surviving activity owning F1 protects F1.
        let survivingProtects = HCFleetLifecyclePlanner.resolveActivityFinishedHandling(
            finishedActivityId: "A2", finishedFleetInstanceId: "F1",
            primaryActivityId: nil, currentFleetInstanceId: nil,
            survivingActivities: [primary], dismissedByUser: true
        )
        #expect(!survivingProtects.shouldRevokeInstance && !survivingProtects.reportUserDismissed)

        // Sole activity A1 dismissed by user with no surviving sibling -> MUST revoke F1 and report userDismissed.
        let soleDismissed = HCFleetLifecyclePlanner.resolveActivityFinishedHandling(
            finishedActivityId: "A1", finishedFleetInstanceId: "F1",
            primaryActivityId: "A1", currentFleetInstanceId: "F1",
            survivingActivities: [], dismissedByUser: true
        )
        #expect(soleDismissed.shouldRevokeInstance && soleDismissed.reportUserDismissed)
    }
}
