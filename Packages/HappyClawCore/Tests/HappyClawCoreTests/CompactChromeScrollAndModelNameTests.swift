import CoreGraphics
import Foundation
import Testing
@testable import HappyClawCore

@Suite("Compact Floating Chrome, Scroll Recovery & Model Display Name Policies (FLP-463)")
struct CompactChromeScrollAndModelNameTests {
    // MARK: - Compact Floating Chrome

    @Test func compactFloatingEligibilityStrictlyRequiresCompactWidthAndPreference() {
        let compactEnabled = CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true)
        #expect(compactEnabled.isEligible)
        #expect(CompactFloatingChromeState.initial.isCollapsed(for: compactEnabled))

        let regularWidth = CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: false)
        #expect(!regularWidth.isEligible)
        #expect(CompactFloatingChromeState.initial.mode(for: regularWidth) == .expanded)

        let prefOff = CompactFloatingChromeInputs(preferenceEnabled: false, isCompactWidth: true)
        #expect(!prefOff.isEligible)
        #expect(CompactFloatingChromeState.initial.mode(for: prefOff) == .expanded)

        let searching = CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, isSearchBarVisible: true)
        #expect(!searching.isEligible)

        let hostedSheet = CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, isHostedSheet: true)
        #expect(!hostedSheet.isEligible)

        // Folded iPhone Duo outer display carries a vertical system toolbar:
        // top-left floating capsule stays disabled (no duplicate `<` / `•••`), while the
        // bottom-right minimalist 2–3 orb glass bubble stays enabled and collapses at rest (FLP-553).
        let verticalSystemToolbar = CompactFloatingChromeInputs(
            preferenceEnabled: true,
            isCompactWidth: true,
            hasVerticalSystemToolbar: true
        )
        #expect(!verticalSystemToolbar.isTopChromeEligible)
        #expect(!verticalSystemToolbar.isEligible)
        #expect(verticalSystemToolbar.isBottomFloatingEligible)
        #expect(CompactFloatingChromeState.initial.mode(for: verticalSystemToolbar) == .floatingPill)
        #expect(CompactFloatingChromeState.initial.isCollapsed(for: verticalSystemToolbar))

        // Dragging and focus-settling still collapse an expanded composer back to the floating pill on folded Duo.
        var duoState = CompactFloatingChromeState.initial
        let t0 = Date(timeIntervalSince1970: 9_000)
        duoState.expandManually(now: t0)
        #expect(!duoState.isCollapsed(for: verticalSystemToolbar))
        let duoCollapsedByDrag = duoState.recordDrag(delta: 30, userDragging: true, inputs: verticalSystemToolbar, now: t0.addingTimeInterval(0.5))
        #expect(duoCollapsedByDrag)
        #expect(duoState.isCollapsed(for: verticalSystemToolbar))
        duoState.expandManually(now: t0)
        let duoCollapsedOnSettle = duoState.handleFocusOrDraftSettled(inputs: verticalSystemToolbar, now: t0.addingTimeInterval(0.5))
        #expect(duoCollapsedOnSettle)
        #expect(duoState.isCollapsed(for: verticalSystemToolbar))

        // Launch-scoped classic chrome override disables compact chrome only in DEBUG builds
        // without touching stored preference; release builds always honor storedPreference.
        #expect(HCCompactFloatingChromeLaunchOverride.isPreferenceEnabled(storedPreference: true, arguments: ["--demo"]))
        #if DEBUG
        #expect(!HCCompactFloatingChromeLaunchOverride.isPreferenceEnabled(
            storedPreference: true,
            arguments: ["--demo", HCCompactFloatingChromeLaunchOverride.classicChromeLaunchArgument]
        ))
        #else
        #expect(HCCompactFloatingChromeLaunchOverride.isPreferenceEnabled(
            storedPreference: true,
            arguments: ["--demo", HCCompactFloatingChromeLaunchOverride.classicChromeLaunchArgument]
        ))
        #endif
        #expect(!HCCompactFloatingChromeLaunchOverride.isPreferenceEnabled(storedPreference: false, arguments: ["--demo"]))
    }

    @Test func compactFloatingGraceWindowAndDragThreshold() {
        let inputs = CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true)
        var state = CompactFloatingChromeState.initial
        let t0 = Date(timeIntervalSince1970: 1_000)

        state.expandManually(now: t0)
        #expect(!state.isCollapsed(for: inputs))

        // Inside 0.35s grace window: even a large drag must not collapse.
        let collapsedTooEarly = state.recordDrag(
            delta: 40,
            userDragging: true,
            inputs: inputs,
            now: t0.addingTimeInterval(0.20)
        )
        #expect(!collapsedTooEarly)
        #expect(state.manuallyExpanded)

        // After 0.35s grace window: programmatic scroll (userDragging == false) must never collapse.
        let collapsedProgrammatic = state.recordDrag(
            delta: 80,
            userDragging: false,
            inputs: inputs,
            now: t0.addingTimeInterval(0.50)
        )
        #expect(!collapsedProgrammatic)
        #expect(state.manuallyExpanded)

        // Small user drag below 24pt stays expanded, then crossing 24pt collapses cleanly.
        let belowThreshold = state.recordDrag(
            delta: 16,
            userDragging: true,
            inputs: inputs,
            now: t0.addingTimeInterval(0.50)
        )
        #expect(!belowThreshold)
        #expect(state.manuallyExpanded)

        let crossedThreshold = state.recordDrag(
            delta: 10,
            userDragging: true,
            inputs: inputs,
            now: t0.addingTimeInterval(0.52)
        )
        #expect(crossedThreshold)
        #expect(!state.manuallyExpanded)
        #expect(state.isCollapsed(for: inputs))
    }

    @Test func compactFloatingStaysExpandedWhenDraftAttachmentsOrApprovalPresent() {
        let t0 = Date(timeIntervalSince1970: 2_000)
        let afterGrace = t0.addingTimeInterval(1.0)

        let blockingCases: [CompactFloatingChromeInputs] = [
            CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, isFocused: true),
            CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, hasDraft: true),
            CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, hasAttachments: true),
            CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, hasAutocompleteMenu: true),
            CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, hasBlockingFooterContent: true),
            CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, hasQueuedItems: true),
            CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, hasReplyQuote: true),
            CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, isAttachMenuPresented: true),
            CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, isModalPresented: true),
            CompactFloatingChromeInputs(preferenceEnabled: true, isCompactWidth: true, isVoiceDictationActive: true),
        ]

        for inputs in blockingCases {
            var state = CompactFloatingChromeState.initial
            state.expandManually(now: t0)
            #expect(state.mode(for: inputs) == .expanded)
            let settledCollapsed = state.handleFocusOrDraftSettled(inputs: inputs, now: afterGrace)
            #expect(!settledCollapsed)
            if inputs.hasDraft || inputs.hasAttachments || inputs.hasBlockingFooterContent || inputs.hasQueuedItems || inputs.hasReplyQuote || inputs.hasAutocompleteMenu || inputs.isAttachMenuPresented || inputs.isModalPresented || inputs.isVoiceDictationActive {
                let dragCollapsed = state.recordDrag(delta: 48, userDragging: true, inputs: inputs, now: afterGrace)
                #expect(!dragCollapsed)
            }
        }
    }

    @Test func contextRingToneAndProgressThresholds() {
        #expect(CompactContextRingTone.resolve(usedPercent: 0) == .normal)
        #expect(CompactContextRingTone.resolve(usedPercent: 79) == .normal)
        #expect(CompactContextRingTone.resolve(usedPercent: 80) == .warning)
        #expect(CompactContextRingTone.resolve(usedPercent: 89) == .warning)
        #expect(CompactContextRingTone.resolve(usedPercent: 90) == .critical)
        #expect(CompactContextRingTone.resolve(usedPercent: 100) == .critical)

        #expect(CompactContextRingTone.progress(usedPercent: 0) == 0)
        #expect(CompactContextRingTone.progress(usedPercent: 1) == 0.04)
        #expect(CompactContextRingTone.progress(usedPercent: 50) == 0.50)
        #expect(CompactContextRingTone.progress(usedPercent: 120) == 1.0)

        // Safe Double -> Int clamping must reject NaN/infinite values and clamp out-of-range inputs before Int conversion.
        #expect(CompactContextRingTone.clampedPercentage(nil) == nil)
        #expect(CompactContextRingTone.clampedPercentage(.nan) == nil)
        #expect(CompactContextRingTone.clampedPercentage(.infinity) == nil)
        #expect(CompactContextRingTone.clampedPercentage(-.infinity) == nil)
        #expect(CompactContextRingTone.clampedPercentage(-12.4) == 0)
        #expect(CompactContextRingTone.clampedPercentage(42.6) == 43)
        #expect(CompactContextRingTone.clampedPercentage(1e30) == 100)
    }

    @Test func appearancePreferencesBackwardCompatibleCompactFloatingChromeDefault() throws {
        let legacyJSON = Data(#"{"colorScheme":"orange","appearanceMode":"dark"}"#.utf8)
        let decoded = try JSONDecoder().decode(AppearancePreferences.self, from: legacyJSON)
        #expect(decoded.compactFloatingChrome == true)

        var disabled = decoded
        disabled.compactFloatingChrome = false
        let roundTripped = try JSONDecoder().decode(AppearancePreferences.self, from: JSONEncoder().encode(disabled))
        #expect(roundTripped.compactFloatingChrome == false)
    }

    // MARK: - Scroll Recovery, Upward Paging & Monotonic Date Dividers

    @Test func streamingGlanceUnder100ptPreservesOffsetProtection() {
        #expect(HCChatScrollRecoveryPolicy.preservesOffsetDuringStreamingGlance(
            isFollowing: true,
            distanceFromBottom: 45,
            isUserPositioned: true
        ))
        #expect(HCChatScrollRecoveryPolicy.preservesOffsetDuringStreamingGlance(
            isFollowing: true,
            distanceFromBottom: 99.5,
            isUserPositioned: true
        ))
        #expect(!HCChatScrollRecoveryPolicy.preservesOffsetDuringStreamingGlance(
            isFollowing: true,
            distanceFromBottom: 100,
            isUserPositioned: true
        ))
        #expect(!HCChatScrollRecoveryPolicy.preservesOffsetDuringStreamingGlance(
            isFollowing: true,
            distanceFromBottom: 45,
            isUserPositioned: false
        ))
        #expect(!HCChatScrollRecoveryPolicy.preservesOffsetDuringStreamingGlance(
            isFollowing: true,
            distanceFromBottom: 45,
            isUserPositioned: true,
            isJumping: true
        ))

        // Intentional glance hold MUST be false when resting flush at the newest edge (<= 5pt)
        // so normal bottom following is never disabled.
        #expect(!HCChatScrollRecoveryPolicy.isHoldingStreamingGlance(
            isFollowing: true,
            distanceFromBottom: 0,
            isUserPositioned: false
        ))
        #expect(!HCChatScrollRecoveryPolicy.isHoldingStreamingGlance(
            isFollowing: true,
            distanceFromBottom: 4,
            isUserPositioned: true
        ))
        #expect(HCChatScrollRecoveryPolicy.isHoldingStreamingGlance(
            isFollowing: true,
            distanceFromBottom: 45,
            isUserPositioned: true
        ))
        #expect(!HCChatScrollRecoveryPolicy.isHoldingStreamingGlance(
            isFollowing: true,
            distanceFromBottom: 100,
            isUserPositioned: true
        ))
    }

    @Test func rebuildRestoreWaitsForLayoutHeightInsteadOfClampingToBottom() {
        // Resting within snap tolerance snaps straight to bottom.
        #expect(HCChatScrollRecoveryPolicy.planRebuildRestore(
            savedGap: 3,
            wasFollowing: true,
            viewportHeight: 700,
            anchorID: "m1"
        ) == .snapToNewest)

        // Scrolled-up reader never snaps back to bottom even when wasFollowing was true.
        #expect(HCChatScrollRecoveryPolicy.planRebuildRestore(
            savedGap: 180,
            wasFollowing: true,
            viewportHeight: 700,
            anchorID: "m1"
        ) == .directOffset(gap: 180, fallbackAnchorID: "m1"))

        // Far-up reader anchors on row when gap exceeds viewport height.
        #expect(HCChatScrollRecoveryPolicy.planRebuildRestore(
            savedGap: 1_200,
            wasFollowing: false,
            viewportHeight: 700,
            anchorID: "m-old"
        ) == .anchorRow("m-old"))

        // Direct target returns nil while rebuilt scroll view has not laid out enough height.
        #expect(HCChatScrollRecoveryPolicy.directRestoreTarget(minOffset: 0, maxOffset: 100, savedGap: 250) == nil)
        // Once content height grows enough to reach savedGap, returns exact restored offset.
        #expect(HCChatScrollRecoveryPolicy.directRestoreTarget(minOffset: 0, maxOffset: 600, savedGap: 250) == 350)
    }

    @Test func olderPagingBudgetResetsOnDragAndBoostsFoldedBackgroundStep() {
        var budget = HCChatOlderPagingBudget(limit: 2)
        let firstClaim = budget.begin(hasMore: true, isLoading: false)
        #expect(firstClaim)
        let duplicateClaim = budget.begin(hasMore: true, isLoading: false)
        #expect(!duplicateClaim) // in-flight guard
        budget.finish()

        let secondClaim = budget.begin(hasMore: true, isLoading: false)
        #expect(secondClaim)
        budget.finish()
        // Exhausted burst limit blocks unattended loop.
        let exhaustedClaim = budget.begin(hasMore: true, isLoading: false)
        #expect(!exhaustedClaim)

        // Fresh user drag resets quota.
        budget.userDragged()
        let postDragClaim = budget.begin(hasMore: true, isLoading: false)
        #expect(postDragClaim)
        budget.finish()

        // Oldest edge leaving viewport also resets quota.
        budget.oldestEdgeCleared()
        #expect(budget.used == 0)

        #expect(budget.shouldPrefetchOnDrag(
            hasMore: true,
            isLoading: false,
            oldestIds: ["m1", "m2"],
            visibleIds: ["m2", "m3"]
        ))
        #expect(!budget.shouldPrefetchOnDrag(
            hasMore: true,
            isLoading: false,
            oldestIds: ["m1", "m2"],
            visibleIds: ["m8", "m9"]
        ))

        #expect(HCChatOlderPagingBudget.pageStep(oldestIsFoldedBackground: false) == 40)
        #expect(HCChatOlderPagingBudget.pageStep(oldestIsFoldedBackground: true) == 100)
    }

    @Test func chatDateDividersRemainStrictlyMonotonicAcrossStaleTimestamps() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day1 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 10))!
        let day2 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 9))!
        let staleDay1 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 23))!
        let day3 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 14))!

        let dividers = HCChatDateDividerPolicy.monotonicDayDividers(
            messages: [
                (id: "m1", date: day1),
                (id: "m2", date: day2),
                // Stale older-day timestamp arrives after day2: must NOT emit a backwards divider.
                (id: "m3-stale", date: staleDay1),
                (id: "m4", date: day3),
            ],
            calendar: calendar,
            now: day3
        )

        #expect(dividers.map(\.messageId) == ["m1", "m2", "m4"])
        #expect(dividers[0].dayStart < dividers[1].dayStart)
        #expect(dividers[1].dayStart < dividers[2].dayStart)
        #expect(dividers[2].label == "今天")
    }

    // MARK: - Adaptive Model Display Names & Draft Boundaries

    @Test func modelDisplayNameCompactCandidates() {
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "Gemini 4 Neon") == "Neon")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "Gemini 3.8 Flash") == "3.8 Flash")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "DeepSeek V4") == "DS V4")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "GPT-6.2 Sol") == "6.2 Sol")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "Claude Opus 4.6") == "Opus 4.6")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "Qwen 3 Max") == "Q3 Max")

        // Already short or generic labels keep nil candidate so they never mutate unnecessarily.
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "Opus 5.5") == nil)
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "自动模型") == nil)
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "") == nil)
    }

    @Test func modelDisplayNameCompactCandidatesForHyphenatedRawIDs() {
        // Gemini family + effort & context-window suffix stripping (FLP-478)
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gemini-4-neon-high") == "Neon")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gemini-4-neon-medium") == "Neon")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gemini-4-neon-low") == "Neon")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gemini-4-neon-xhigh") == "Neon")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gemini-4-neon-max") == "Neon")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gemini-4-neon-high[1m]") == "Neon")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gemini-3.8-flash") == "3.8 Flash")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gemini-2.5-pro") == "2.5 Pro")

        // Claude family
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "claude-opus-5-6") == "Opus 5.6")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "claude-sonnet-5-6") == "Sonnet 5.6")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "claude-opus-5-6-high[1m]") == "Opus 5.6")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "claude-3-7-sonnet-20250219") == "3.7 Sonnet")

        // GPT, DeepSeek & Qwen families
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gpt-6.3-astra") == "6.3 Astra")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gpt-6.3-astra-high") == "6.3 Astra")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "gpt-5.4-mini") == "5.4 Mini")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "deepseek-v4") == "DS V4")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "deepseek-r1") == "DS R1")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "qwen-3-max") == "Q3 Max")
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "qwen-2.5-coder") == "Q2.5 Coder")

        // Unrecognized hyphenated IDs still strip trailing effort/context markers.
        #expect(HCModelDisplayNamePolicy.compactCandidate(for: "custom-model-high[1m]") == "custom-model")
    }

    @Test func composerDraftBoundariesStayStableDuringOrdinaryTyping() {
        let empty = HCComposerDraftBoundaries.evaluate("   \n")
        #expect(empty.isEmpty)
        #expect(!empty.hasSlashPrefix)
        #expect(!empty.hasMentionTrigger)
        #expect(!empty.offersPageEditor)

        let firstChar = HCComposerDraftBoundaries.evaluate("H")
        let fullSentence = HCComposerDraftBoundaries.evaluate("Hello world, typing steadily without triggers")
        #expect(!firstChar.isEmpty)
        #expect(firstChar == fullSentence)

        let slash = HCComposerDraftBoundaries.evaluate("/review")
        #expect(slash.hasSlashPrefix)
        #expect(!slash.hasMentionTrigger)

        let mention = HCComposerDraftBoundaries.evaluate("check @README.md")
        #expect(!mention.hasSlashPrefix)
        #expect(mention.hasMentionTrigger)

        let multiLine = HCComposerDraftBoundaries.evaluate("1\n2\n3\n4")
        #expect(multiLine.offersPageEditor)
    }
}
