import Foundation
import Testing
@testable import HappyClawCore

struct FleetActivityStateTests {
    @Test("Fleet phase follows strict urgency precedence: needsYou > working > failed > done > none")
    func phasePrecedence() {
        #expect(HCFleetState(needsYou: 1, working: 2, failed: 3, done: 4).phase == .needsYou)
        #expect(HCFleetState(needsYou: 0, working: 2, failed: 3, done: 4).phase == .working)
        #expect(HCFleetState(needsYou: 0, working: 0, failed: 1, done: 4).phase == .failed)
        #expect(HCFleetState(needsYou: 0, working: 0, failed: 0, done: 2).phase == .done)
        #expect(HCFleetState().phase == .none)
    }

    @Test("Compact Dynamic Island sides pair working + done (Persona screenshot) and fall back to timer when only working")
    func compactIslandCellPairing() {
        let startA = Date(timeIntervalSince1970: 1_700_000_000)
        let startB = Date(timeIntervalSince1970: 1_700_000_060)

        // Screenshot scenario: 2 working + 2 done -> leading working(2), trailing done(2)
        let workingAndDone = HCFleetState(
            working: 2,
            done: 2,
            items: [
                HCFleetItem(id: "w1", kind: .working, title: "实现灵动岛", place: "happyclaw", since: startA.timeIntervalSince1970),
                HCFleetItem(id: "w2", kind: .working, title: "运行回归测试", place: "happyclaw", since: startB.timeIntervalSince1970)
            ]
        )
        let pair1 = HCIslandCell.sides(workingAndDone)
        #expect(pair1.left == .working(2))
        #expect(pair1.right == .done(2))
        #expect(pair1.left.saysItsState == true)
        #expect(pair1.right.saysItsState == false)
        #expect(workingAndDone.hiddenCount(showing: 2) == 2)

        // NeedsYou + working + done -> leading needsYou, trailing working
        let needsAndWorking = HCFleetState(needsYou: 1, working: 2, done: 3)
        let pair2 = HCIslandCell.sides(needsAndWorking)
        #expect(pair2.left == .needsYou(1))
        #expect(pair2.right == .working(2))

        // Only working -> leading working, trailing elapsed timer anchored to earliest start
        let onlyWorking = HCFleetState(
            working: 2,
            items: [
                HCFleetItem(id: "w2", kind: .working, title: "后启动", since: startB.timeIntervalSince1970),
                HCFleetItem(id: "w1", kind: .working, title: "先启动", since: startA.timeIntervalSince1970)
            ]
        )
        let pair3 = HCIslandCell.sides(onlyWorking)
        #expect(pair3.left == .working(2))
        #expect(pair3.right == .timer(startA))

        // Only done -> leading done, trailing empty
        let onlyDone = HCFleetState(done: 1)
        let pair4 = HCIslandCell.sides(onlyDone)
        #expect(pair4.left == .done(1))
        #expect(pair4.right == .empty)

        // Empty -> both empty, minimal empty
        let empty = HCFleetState.empty
        #expect(HCIslandCell.sides(empty) == (.empty, .empty))
        #expect(HCIslandCell.minimal(empty) == .empty)
    }

    @Test("Width-limited glyph look switches to ring for 10..99 and 99+ for 100+")
    func islandGlyphLookResolution() {
        #expect(HCIslandGlyphLook.resolve(count: 1, limited: false) == .pair)
        #expect(HCIslandGlyphLook.resolve(count: 9, limited: true) == .pair)
        #expect(HCIslandGlyphLook.resolve(count: 10, limited: false) == .pair)
        #expect(HCIslandGlyphLook.resolve(count: 10, limited: true) == .ring)
        #expect(HCIslandGlyphLook.resolve(count: 99, limited: true) == .ring)
        #expect(HCIslandGlyphLook.resolve(count: 100, limited: false) == .many)
        #expect(HCIslandGlyphLook.resolve(count: 100, limited: true) == .many)
    }

    @Test("Snapshot builder deduplicates safely, prioritizes urgently, preserves exact totals, and bounds JSON under 4 KB")
    func snapshotBuilderBoundsAndOrdering() throws {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let longTitle = String(repeating: "超长会话标题测试", count: 20)
        let longDetail = String(repeating: "详细问题描述内容", count: 20)
        let urlA = HCSystemRoute.session(workspace: "web:home", id: "s-1").url

        var sources: [HCFleetSourceItem] = [
            // Duplicate id with lower & higher priority — must never trap and must keep higher priority (.question)
            HCFleetSourceItem(id: "dup", kind: .working, title: "旧状态", place: "Home", since: base, deepLink: urlA),
            HCFleetSourceItem(id: "dup", kind: .question, title: longTitle, place: "Home\nMain", detail: longDetail, since: base.addingTimeInterval(30), deepLink: urlA),
            HCFleetSourceItem(id: "appr", kind: .approval, title: "需要批准", place: "Prod", detail: "确认部署", since: base.addingTimeInterval(20), deepLink: urlA),
            HCFleetSourceItem(id: "work-old", kind: .working, title: "最早任务", place: "Core", since: base.addingTimeInterval(-300), deepLink: urlA, progress: HCFleetProgress(done: 2, total: 5)),
            HCFleetSourceItem(id: "work-new", kind: .working, title: "较新任务", place: "Core", since: base.addingTimeInterval(-10), deepLink: urlA),
            HCFleetSourceItem(id: "fail-1", kind: .failed, title: "构建失败", place: "CI", detail: "退出码 1", since: base.addingTimeInterval(-5), deepLink: urlA)
        ]
        for idx in 1...12 {
            sources.append(HCFleetSourceItem(
                id: "done-\(idx)",
                kind: .done,
                title: "已完成任务 \(idx) \(longTitle)",
                place: "Workspace-\(idx)",
                detail: longDetail,
                since: base.addingTimeInterval(Double(idx)),
                deepLink: urlA
            ))
        }

        let look = HCFleetAvatarLook(style: .persona, accentPreset: .emerald, colorScheme: .teal)
        let state = HCFleetSnapshotBuilder.build(from: sources, avatarLook: look)

        #expect(state.needsYou == 2)
        #expect(state.working == 2)
        #expect(state.failed == 1)
        #expect(state.done == 12)
        #expect(state.totalCount == 17)
        #expect(state.items.count == HCFleetSnapshotBuilder.defaultMaxItems)
        #expect(state.hiddenCount(showing: 2) == 15)
        #expect(state.hiddenCount(showing: 4) == 13)
        #expect(state.avatarLook == look)

        // Strict ordering: question -> approval -> oldest working -> newer working
        #expect(state.items.map(\.id) == ["dup", "appr", "work-old", "work-new"])
        #expect(state.items[0].title.count <= HCFleetSnapshotBuilder.maxTitleLength)
        #expect(state.items[0].detail.count <= HCFleetSnapshotBuilder.maxDetailLength)
        #expect(!state.items[0].place.contains("\n"))
        #expect(state.items[2].progress?.fraction == 0.4)

        // ActivityKit enforces a strict 4 KB payload ceiling; stay well under 2 KB.
        let encoded = try JSONEncoder().encode(state)
        #expect(encoded.count < 2_048)

        let roundTripped = try JSONDecoder().decode(HCFleetState.self, from: encoded)
        #expect(roundTripped == state)
    }

    @Test("Lenient Codable handles partial payloads, unknown future enum values, and malformed deep links")
    func lenientCodableBackwardCompatibility() throws {
        let legacyOrFutureJSON = Data("""
        {
          "working": 1,
          "items": [
            {
              "id": "x1",
              "kind": "future_kind_v99",
              "title": "兼容任务",
              "since": -5,
              "deepLink": "https://evil.example/phish",
              "progress": { "done": 9, "total": 4 }
            }
          ],
          "avatarLook": {
            "style": "future_icon",
            "accent": "future_accent",
            "scheme": "future_scheme"
          }
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(HCFleetState.self, from: legacyOrFutureJSON)
        #expect(decoded.needsYou == 0)
        #expect(decoded.working == 1)
        #expect(decoded.done == 0)
        #expect(decoded.items.count == 1)
        #expect(decoded.items[0].kind == .working)
        #expect(decoded.items[0].since == nil)
        #expect(decoded.items[0].deepLinkURL == HCSystemRoute.pending.url)
        #expect(decoded.items[0].progress == HCFleetProgress(done: 4, total: 4))
        #expect(decoded.avatarLook.iconStyle == .classic)
        #expect(decoded.avatarLook.accentPreset == .themeDefault)
        #expect(decoded.avatarLook.colorScheme == .orange)
    }

    @Test("Whole-activity deep link opens the single item directly, or Pending/Chat when multiple items exist")
    func wholeActivityDeepLinkSelection() {
        let sessionURL = HCSystemRoute.session(workspace: "web:proj", id: "s42").url
        let single = HCFleetState(
            working: 1,
            items: [HCFleetItem(id: "s42", kind: .working, title: "单一任务", deepLink: sessionURL.absoluteString)]
        )
        #expect(single.wholeDeepLinkURL == sessionURL)

        let multiNeeds = HCFleetState(needsYou: 1, working: 1, items: [
            HCFleetItem(id: "a", kind: .question, title: "问题", deepLink: sessionURL.absoluteString),
            HCFleetItem(id: "b", kind: .working, title: "执行", deepLink: sessionURL.absoluteString)
        ])
        #expect(multiNeeds.wholeDeepLinkURL == HCSystemRoute.pending.url)

        let multiWorking = HCFleetState(working: 2, items: [
            HCFleetItem(id: "a", kind: .working, title: "执行 1", deepLink: sessionURL.absoluteString),
            HCFleetItem(id: "b", kind: .working, title: "执行 2", deepLink: sessionURL.absoluteString)
        ])
        #expect(multiWorking.wholeDeepLinkURL == HCSystemRoute.tab(.chat).url)
    }

    @Test("Lifecycle planner handles start, deduped update, 30s heartbeat, 3-minute completion retention, and immediate disable/logout cleanup")
    func lifecyclePlannerTransitions() {
        let active = HCFleetState(working: 1, items: [HCFleetItem(id: "w1", kind: .working, title: "任务 1")])
        let updated = HCFleetState(working: 2, done: 1, items: [HCFleetItem(id: "w1", kind: .working, title: "任务 1")])
        let doneOnly = HCFleetState(done: 1, items: [HCFleetItem(id: "w1", kind: .done, title: "任务 1")])

        // 1. Start only in foreground when authorized
        #expect(HCFleetLifecyclePlanner.plan(
            enabled: true, allowStart: true, areActivitiesAuthorized: true,
            sameIdentity: false, hasExistingActivity: false,
            state: active, lastPublishedState: nil, secondsSinceLastRefresh: .greatestFiniteMagnitude
        ) == .start(state: active))

        #expect(HCFleetLifecyclePlanner.plan(
            enabled: true, allowStart: false, areActivitiesAuthorized: true,
            sameIdentity: false, hasExistingActivity: false,
            state: active, lastPublishedState: nil, secondsSinceLastRefresh: .greatestFiniteMagnitude
        ) == .noop)

        #expect(HCFleetLifecyclePlanner.plan(
            enabled: true, allowStart: true, areActivitiesAuthorized: false,
            sameIdentity: false, hasExistingActivity: false,
            state: active, lastPublishedState: nil, secondsSinceLastRefresh: .greatestFiniteMagnitude
        ) == .noop)

        // 2. Skip redundant updates within heartbeat window, update on change or >= 30s
        #expect(HCFleetLifecyclePlanner.plan(
            enabled: true, allowStart: true, areActivitiesAuthorized: true,
            sameIdentity: true, hasExistingActivity: true,
            state: active, lastPublishedState: active, secondsSinceLastRefresh: 12
        ) == .noop)

        #expect(HCFleetLifecyclePlanner.plan(
            enabled: true, allowStart: true, areActivitiesAuthorized: true,
            sameIdentity: true, hasExistingActivity: true,
            state: active, lastPublishedState: active, secondsSinceLastRefresh: 30
        ) == .update(state: active))

        #expect(HCFleetLifecyclePlanner.plan(
            enabled: true, allowStart: true, areActivitiesAuthorized: true,
            sameIdentity: true, hasExistingActivity: true,
            state: updated, lastPublishedState: active, secondsSinceLastRefresh: 2
        ) == .update(state: updated))

        // 3. Active -> doneOnly ends gracefully with 180s retention
        #expect(HCFleetLifecyclePlanner.plan(
            enabled: true, allowStart: true, areActivitiesAuthorized: true,
            sameIdentity: true, hasExistingActivity: true,
            state: doneOnly, lastPublishedState: active, secondsSinceLastRefresh: 5
        ) == .endGracefully(finalState: doneOnly, dismissAfterSeconds: HCFleetLifecyclePlanner.terminalRetentionSeconds))

        // 4. Done-only without existing activity stays noop
        #expect(HCFleetLifecyclePlanner.plan(
            enabled: true, allowStart: true, areActivitiesAuthorized: true,
            sameIdentity: true, hasExistingActivity: false,
            state: doneOnly, lastPublishedState: nil, secondsSinceLastRefresh: 5
        ) == .noop)

        // 5. Disabled or identity mismatch ends immediately
        #expect(HCFleetLifecyclePlanner.plan(
            enabled: false, allowStart: true, areActivitiesAuthorized: true,
            sameIdentity: true, hasExistingActivity: true,
            state: active, lastPublishedState: active, secondsSinceLastRefresh: 5
        ) == .endImmediately(finalState: HCFleetState(avatarLook: active.avatarLook)))

        #expect(HCFleetLifecyclePlanner.plan(
            enabled: true, allowStart: true, areActivitiesAuthorized: true,
            sameIdentity: false, hasExistingActivity: true,
            state: active, lastPublishedState: active, secondsSinceLastRefresh: 5
        ) == .endImmediately(finalState: HCFleetState(avatarLook: active.avatarLook)))
    }

    @Test("Reconcile planner ignores ended/dismissed retention activities, starts fresh on new work, deduplicates live islands, and handles identity switches")
    func reconcilePlannerActivityStateLifecycle() {
        let active = HCFleetState(working: 1, items: [HCFleetItem(id: "w1", kind: .working, title: "任务 1")])
        let doneOnly = HCFleetState(done: 1, items: [HCFleetItem(id: "w1", kind: .done, title: "任务 1")])

        // 1. After graceful end, ActivityKit keeps the `.ended` activity in `.activities` for 3 minutes.
        //    When a new task starts inside that window, reconcile MUST return `.start`, never `.update` on the `.ended` activity!
        let endedActivity = HCFleetExistingActivity(id: "act-ended", identity: "id-A", lifecycleState: .ended)
        let newWorkPlan = HCFleetLifecyclePlanner.planReconcile(
            existing: [endedActivity],
            identity: "id-A",
            enabled: true,
            allowStart: true,
            areActivitiesAuthorized: true,
            state: active,
            lastPublishedActivityID: nil,
            lastPublishedState: nil,
            secondsSinceLastRefresh: .greatestFiniteMagnitude
        )
        #expect(newWorkPlan.primaryActivityID == nil)
        #expect(newWorkPlan.duplicateLiveActivityIDs.isEmpty)
        #expect(newWorkPlan.action == .start(state: active))
        #expect(newWorkPlan.shouldStartAfterImmediateEnd == false)

        // 2. While done-only with an `.ended` activity still in retention, a 30s heartbeat MUST be `.noop`
        //    so it never re-ends the `.ended` activity or resets its 3-minute dismissal countdown.
        let heartbeatWhileEnded = HCFleetLifecyclePlanner.planReconcile(
            existing: [endedActivity],
            identity: "id-A",
            enabled: true,
            allowStart: true,
            areActivitiesAuthorized: true,
            state: doneOnly,
            lastPublishedActivityID: nil,
            lastPublishedState: nil,
            secondsSinceLastRefresh: 35
        )
        #expect(heartbeatWhileEnded.primaryActivityID == nil)
        #expect(heartbeatWhileEnded.action == .noop)

        // 3. Dismissed activities are also ignored cleanly.
        let dismissedActivity = HCFleetExistingActivity(id: "act-dismissed", identity: "id-A", lifecycleState: .dismissed)
        let afterDismiss = HCFleetLifecyclePlanner.planReconcile(
            existing: [dismissedActivity],
            identity: "id-A",
            enabled: true,
            allowStart: true,
            areActivitiesAuthorized: true,
            state: active,
            lastPublishedActivityID: nil,
            lastPublishedState: nil,
            secondsSinceLastRefresh: 10
        )
        #expect(afterDismiss.action == .start(state: active))

        // 4. Stale live activity is still treated as live primary and updated; duplicate live activity is ended,
        //    while co-existing `.ended` activity is NOT included in duplicate cleanup.
        let staleLive = HCFleetExistingActivity(id: "act-stale", identity: "id-A", lifecycleState: .stale)
        let dupLive = HCFleetExistingActivity(id: "act-dup", identity: "id-A", lifecycleState: .active)
        let dedupPlan = HCFleetLifecyclePlanner.planReconcile(
            existing: [endedActivity, staleLive, dupLive],
            identity: "id-A",
            enabled: true,
            allowStart: true,
            areActivitiesAuthorized: true,
            state: active,
            lastPublishedActivityID: "act-stale",
            lastPublishedState: active,
            secondsSinceLastRefresh: 35
        )
        #expect(dedupPlan.primaryActivityID == "act-stale")
        #expect(dedupPlan.duplicateLiveActivityIDs == ["act-dup"])
        #expect(dedupPlan.action == .update(state: active))

        // 5. Identity mismatch with active work ends old live activity immediately AND schedules immediate restart.
        let oldIdentityLive = HCFleetExistingActivity(id: "act-old", identity: "id-OLD", lifecycleState: .active)
        let switchActivePlan = HCFleetLifecyclePlanner.planReconcile(
            existing: [oldIdentityLive],
            identity: "id-NEW",
            enabled: true,
            allowStart: true,
            areActivitiesAuthorized: true,
            state: active,
            lastPublishedActivityID: "act-old",
            lastPublishedState: active,
            secondsSinceLastRefresh: 5
        )
        #expect(switchActivePlan.primaryActivityID == "act-old")
        #expect(switchActivePlan.action == .endImmediately(finalState: HCFleetState(avatarLook: active.avatarLook)))
        #expect(switchActivePlan.shouldStartAfterImmediateEnd == true)

        // 6. Identity mismatch when disabled or idle ends immediately WITHOUT restarting.
        let switchDisabledPlan = HCFleetLifecyclePlanner.planReconcile(
            existing: [oldIdentityLive],
            identity: "id-NEW",
            enabled: false,
            allowStart: true,
            areActivitiesAuthorized: true,
            state: active,
            lastPublishedActivityID: "act-old",
            lastPublishedState: active,
            secondsSinceLastRefresh: 5
        )
        #expect(switchDisabledPlan.action == .endImmediately(finalState: HCFleetState(avatarLook: active.avatarLook)))
        #expect(switchDisabledPlan.shouldStartAfterImmediateEnd == false)
    }

    @Test("Worst-case CJK + multi-codepoint ZWJ emoji items stay strictly within 3 KB serialized payload ceiling")
    func worstCaseUTF8PayloadStaysUnderActivityKitBudget() throws {
        // Each ZWJ family emoji ("👨‍👩‍👧‍👦") is 1 Swift Character but 25 UTF-8 bytes.
        let zwjBurst = String(repeating: "👨‍👩‍👧‍👦中", count: 40) // 80 chars, 1,120 UTF-8 bytes
        let longLink = try #require(URL(string: "happyclaw://session?workspace=\(String(repeating: "a", count: 180))&id=\(String(repeating: "b", count: 180))"))
        let base = Date(timeIntervalSince1970: 1_760_000_000)

        let worstSources: [HCFleetSourceItem] = [
            HCFleetSourceItem(
                id: "1-\(zwjBurst)",
                kind: .question,
                title: "问题\(zwjBurst)",
                place: "工作区\(zwjBurst)",
                detail: "详情\(zwjBurst)",
                since: base.addingTimeInterval(40),
                deepLink: longLink,
                isBackground: true,
                progress: HCFleetProgress(done: 3, total: 5)
            ),
            HCFleetSourceItem(
                id: "2-\(zwjBurst)",
                kind: .approval,
                title: "批准\(zwjBurst)",
                place: "工作区\(zwjBurst)",
                detail: "详情\(zwjBurst)",
                since: base.addingTimeInterval(30),
                deepLink: longLink,
                isBackground: true
            ),
            HCFleetSourceItem(
                id: "3-\(zwjBurst)",
                kind: .working,
                title: "运行\(zwjBurst)",
                place: "工作区\(zwjBurst)",
                detail: "详情\(zwjBurst)",
                since: base.addingTimeInterval(-300),
                deepLink: longLink,
                progress: HCFleetProgress(done: 1, total: 4)
            ),
            HCFleetSourceItem(
                id: "4-\(zwjBurst)",
                kind: .failed,
                title: "异常\(zwjBurst)",
                place: "工作区\(zwjBurst)",
                detail: "详情\(zwjBurst)",
                since: base.addingTimeInterval(20),
                deepLink: longLink
            )
        ]

        let state = HCFleetSnapshotBuilder.build(from: worstSources)
        let encoded = try JSONEncoder().encode(state)
        #expect(encoded.count <= HCFleetSnapshotBuilder.maxEncodedPayloadBytes)
        #expect(encoded.count < 4_096)
        // Exact fleet counts and strict priority order survive UTF-8 bounding.
        #expect(state.needsYou == 2)
        #expect(state.working == 1)
        #expect(state.failed == 1)
        #expect(state.items.count == 4)
        #expect(state.items.map(\.kind) == [.question, .approval, .working, .failed])
        for item in state.items {
            #expect(item.id.utf8.count <= HCFleetSnapshotBuilder.maxIDUTF8Bytes)
            #expect(item.title.utf8.count <= HCFleetSnapshotBuilder.maxTitleUTF8Bytes)
            #expect(item.place.utf8.count <= HCFleetSnapshotBuilder.maxPlaceUTF8Bytes)
            #expect(item.detail.utf8.count <= HCFleetSnapshotBuilder.maxDetailUTF8Bytes)
            #expect(item.deepLink.utf8.count <= HCFleetSnapshotBuilder.maxDeepLinkUTF8Bytes)
        }

        // Under an artificially tight budget (650 B), enforcePayloadBudget progressively trims detail -> place -> title -> trailing items
        // while keeping exact counts and valid JSON round-trip.
        let tightlyBounded = HCFleetSnapshotBuilder.build(from: worstSources, maxPayloadBytes: 650)
        let tightEncoded = try JSONEncoder().encode(tightlyBounded)
        #expect(tightEncoded.count <= 650)
        #expect(tightlyBounded.needsYou == 2)
        #expect(tightlyBounded.working == 1)
        #expect(tightlyBounded.failed == 1)
        #expect(tightlyBounded.items.count < 4)
        #expect(Set(tightlyBounded.items.map(\.id)).count == tightlyBounded.items.count)
        let roundTripped = try JSONDecoder().decode(HCFleetState.self, from: tightEncoded)
        #expect(roundTripped == tightlyBounded)
    }

    @Test("Start failure cooldown retries silently while notifying the user at most once per identity")
    func startFailureCooldownAndOncePerIdentityToast() {
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        var notified: Set<String> = []

        // First failure: allowed to attempt and notifies once.
        #expect(HCFleetLifecyclePlanner.shouldAttemptStartAfterFailure(
            lastFailureIdentity: nil, lastFailureAt: nil, identity: "id-A", now: t0
        ))
        #expect(HCFleetLifecyclePlanner.shouldNotifyStartFailure(notifiedIdentities: notified, identity: "id-A"))
        notified.insert("id-A")

        // Within 60s cooldown: skip retry and do NOT notify.
        #expect(!HCFleetLifecyclePlanner.shouldAttemptStartAfterFailure(
            lastFailureIdentity: "id-A", lastFailureAt: t0, identity: "id-A", now: t0.addingTimeInterval(30)
        ))
        #expect(!HCFleetLifecyclePlanner.shouldNotifyStartFailure(notifiedIdentities: notified, identity: "id-A"))

        // After 60s cooldown: silent retry IS permitted, but toast remains suppressed for the same identity.
        #expect(HCFleetLifecyclePlanner.shouldAttemptStartAfterFailure(
            lastFailureIdentity: "id-A", lastFailureAt: t0, identity: "id-A", now: t0.addingTimeInterval(60)
        ))
        #expect(!HCFleetLifecyclePlanner.shouldNotifyStartFailure(notifiedIdentities: notified, identity: "id-A"))

        // Switching identity or clearing on success re-enables one-time notification.
        #expect(HCFleetLifecyclePlanner.shouldAttemptStartAfterFailure(
            lastFailureIdentity: "id-A", lastFailureAt: t0, identity: "id-B", now: t0.addingTimeInterval(5)
        ))
        #expect(HCFleetLifecyclePlanner.shouldNotifyStartFailure(notifiedIdentities: notified, identity: "id-B"))
        notified.remove("id-A")
        #expect(HCFleetLifecyclePlanner.shouldNotifyStartFailure(notifiedIdentities: notified, identity: "id-A"))
    }

    @Test("Temporary disconnect preserves live island as-is instead of falsely ending with all-done")
    func temporaryDisconnectPreservesExistingActivity() {
        let activeLive = HCFleetExistingActivity(id: "act-1", identity: "id-A", lifecycleState: .active)
        let emptyState = HCFleetState.empty

        // Transient reconnect/re-auth while keeping the same identity must NOT endGracefully ("all done").
        let reconnectPlan = HCFleetLifecyclePlanner.planReconcile(
            existing: [activeLive],
            identity: "id-A",
            enabled: true,
            allowStart: true,
            areActivitiesAuthorized: true,
            isTemporarilyDisconnected: true,
            state: emptyState,
            lastPublishedActivityID: "act-1",
            lastPublishedState: HCFleetState(working: 1),
            secondsSinceLastRefresh: 45
        )
        #expect(reconnectPlan.action == .noop)
        #expect(reconnectPlan.shouldStartAfterImmediateEnd == false)

        // Disabling Live Activities or switching identity during disconnect still ends immediately.
        let disablePlan = HCFleetLifecyclePlanner.planReconcile(
            existing: [activeLive],
            identity: "id-A",
            enabled: false,
            allowStart: true,
            areActivitiesAuthorized: true,
            isTemporarilyDisconnected: true,
            state: emptyState,
            lastPublishedActivityID: "act-1",
            lastPublishedState: HCFleetState(working: 1),
            secondsSinceLastRefresh: 45
        )
        #expect(disablePlan.action == .endImmediately(finalState: emptyState))
        #expect(disablePlan.shouldStartAfterImmediateEnd == false)
    }

    @Test("Width-limited compact trailing elevates highest-urgency count and never emits timer")
    func widthLimitedCompactTrailingPreservesUrgentCount() {
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let onlyWorking = HCFleetState(
            working: 2,
            items: [HCFleetItem(id: "w1", kind: .working, title: "运行中", since: start.timeIntervalSince1970)]
        )
        #expect(HCIslandCell.compactTrailing(for: onlyWorking, limited: false) == .timer(start))
        #expect(HCIslandCell.compactTrailing(for: onlyWorking, limited: true) == .working(2))

        let needsAndWorking = HCFleetState(needsYou: 1, working: 3, done: 2)
        #expect(HCIslandCell.compactTrailing(for: needsAndWorking, limited: false) == .working(3))
        #expect(HCIslandCell.compactTrailing(for: needsAndWorking, limited: true) == .needsYou(1))

        let doneOnly = HCFleetState(done: 4)
        #expect(HCIslandCell.compactTrailing(for: doneOnly, limited: false) == .empty)
        #expect(HCIslandCell.compactTrailing(for: doneOnly, limited: true) == .done(4))

        let failedOnly = HCFleetState(failed: 1)
        #expect(HCIslandCell.compactTrailing(for: failedOnly, limited: false) == .empty)
        #expect(HCIslandCell.compactTrailing(for: failedOnly, limited: true) == .failed(1))

        #expect(HCIslandCell.compactTrailing(for: .empty, limited: true) == .empty)
    }

    @Test("Lock Screen visible row budget caps tall two-line cards to stay within iOS ~160pt height limit")
    func lockScreenRowBudgetPreventsVerticalOverflow() {
        let singleLine = HCFleetItem(id: "w1", kind: .working, title: "编译测试")
        let twoLineA = HCFleetItem(id: "q1", kind: .question, title: "需要确认", detail: "是否继续部署到外部测试组？")
        let twoLineB = HCFleetItem(id: "a1", kind: .approval, title: "等待批准", detail: "上传 TestFlight 构建")
        let twoLineWork = HCFleetItem(id: "w2", kind: .working, title: "构建流水线", progress: HCFleetProgress(done: 2, total: 5))

        // Three single-line rows fit cleanly with or without the stale header.
        let threeSingle = HCFleetState(working: 3, items: [
            singleLine,
            HCFleetItem(id: "w2", kind: .working, title: "运行检查"),
            HCFleetItem(id: "w3", kind: .working, title: "打包归档")
        ])
        #expect(threeSingle.lockScreenMaxVisibleRows(isStale: false) == 3)
        #expect(threeSingle.lockScreenMaxVisibleRows(isStale: true) == 3)

        // Two or more two-line items clamp to 2 rows so Lock Screen never clips.
        let twoTall = HCFleetState(needsYou: 2, working: 1, items: [twoLineA, twoLineB, singleLine])
        #expect(twoTall.lockScreenMaxVisibleRows(isStale: false) == 2)
        #expect(twoTall.lockScreenMaxVisibleRows(isStale: true) == 2)

        // One two-line item fits in 3 rows when fresh, and clamps to 2 rows when the stale banner adds a header line.
        let oneTall = HCFleetState(working: 3, items: [twoLineWork, singleLine, HCFleetItem(id: "w3", kind: .working, title: "同步")])
        #expect(oneTall.lockScreenMaxVisibleRows(isStale: false) == 3)
        #expect(oneTall.lockScreenMaxVisibleRows(isStale: true) == 2)
    }

    @Test("Missing item id in legacy/partial JSON decodes deterministically across repeated reads")
    func missingItemIDDecodesDeterministically() throws {
        let missingIDJSON = Data("""
        {
          "working": 1,
          "items": [
            {
              "kind": "working",
              "title": "无 ID 兼容任务",
              "deepLink": "happyclaw://pending"
            }
          ]
        }
        """.utf8)

        let first = try JSONDecoder().decode(HCFleetState.self, from: missingIDJSON)
        let second = try JSONDecoder().decode(HCFleetState.self, from: missingIDJSON)
        #expect(first == second)
        #expect(first.items.count == 1)
        #expect(first.items[0].id.hasPrefix("fallback:"))
    }
}
