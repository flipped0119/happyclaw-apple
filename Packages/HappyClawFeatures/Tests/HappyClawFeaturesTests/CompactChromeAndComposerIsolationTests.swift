import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import Observation
import os
import Testing
@testable import HappyClawFeatures

@Suite("FLP-463 Compact Chrome, Draft Boundary Isolation & Monotonic Day Dividers")
@MainActor
struct CompactChromeAndComposerIsolationTests {
    private func makeIsolatedEnvironment(suite: String) throws -> AppEnvironment {
        let defaults = try #require(TestDefaults.suite(named: suite))
        return AppEnvironment(
            userDefaults: defaults,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
    }

    @Test func sceneSessionDraftBoundariesIgnoreOrdinaryKeystrokes() throws {
        let env = try makeIsolatedEnvironment(suite: "flp463-draft-boundaries")
        let scene = env.makeSceneSession()

        #expect(scene.composerDraftBoundaries == HCComposerDraftBoundaries.empty)

        scene.composerText = "H"
        let afterFirst = scene.composerDraftBoundaries
        #expect(!afterFirst.isEmpty)
        #expect(!afterFirst.hasSlashPrefix)
        #expect(!afterFirst.hasMentionTrigger)

        // Ordinary typing keeps boundaries identical so outer GlassChatComposer does not redraw.
        scene.composerText = "Hello world"
        #expect(scene.composerDraftBoundaries == afterFirst)

        // Boundary crossings flip immediately.
        scene.composerText = "/review"
        #expect(scene.composerDraftBoundaries.hasSlashPrefix)

        scene.composerText = "inspect @README.md"
        #expect(!scene.composerDraftBoundaries.hasSlashPrefix)
        #expect(scene.composerDraftBoundaries.hasMentionTrigger)

        scene.composerText = ""
        #expect(scene.composerDraftBoundaries == HCComposerDraftBoundaries.empty)
    }

    @Test func compactFloatingControllerTransitionsAndReset() {
        let controller = HCCompactFloatingController()
        let t0 = Date(timeIntervalSince1970: 5_000)

        let compactInputs = controller.inputs(
            preferenceEnabled: true,
            isCompactWidth: true,
            hasActiveSession: true,
            isSearchBarVisible: false,
            isFocused: false
        )
        #expect(controller.state.isCollapsed(for: compactInputs))

        controller.expandAndFocus(now: t0)
        #expect(controller.state.manuallyExpanded)
        #expect(controller.pendingFocusRequest != nil)
        let focusTakenFirst = controller.pendingFocusRequest.map { controller.takeFocus($0) }
        #expect(focusTakenFirst == true)
        #expect(controller.pendingFocusRequest == nil)

        controller.expandAndAttach(.photoLibrary, now: t0)
        let firstAttach = controller.takeAttachAction()
        #expect(firstAttach == .photoLibrary)
        let secondAttach = controller.takeAttachAction()
        #expect(secondAttach == nil)

        controller.hasDraft = true
        controller.hasBlockingFooter = true
        controller.resetForConversationSwitch()
        #expect(!controller.state.manuallyExpanded)
        #expect(!controller.hasDraft)
        #expect(!controller.hasBlockingFooter)

        // Switching between two sessions that BOTH have drafts / blocking approvals must keep
        // incoming blockers active instead of leaving them cleared.
        let sessionB = HCCompactFloatingController.BlockerSnapshot(
            sessionKey: "ws:b",
            hasDraft: true,
            hasAttachments: false,
            hasQueuedItems: true,
            hasReplyQuote: false,
            hasBlockingFooter: true
        )
        controller.resetForConversationSwitch(incoming: sessionB)
        #expect(controller.hasDraft)
        #expect(controller.hasQueuedItems)
        #expect(controller.hasBlockingFooter)
        let sessionBInputs = controller.inputs(
            preferenceEnabled: true,
            isCompactWidth: true,
            hasActiveSession: true,
            isSearchBarVisible: false,
            isFocused: false
        )
        #expect(!controller.isCollapsed(for: sessionBInputs))

        // Presenting a composer modal (model picker / photo / file / camera) past the grace window
        // must prevent focus-dismiss collapse so the modal host stays mounted.
        controller.resetForConversationSwitch()
        controller.expandAndFocus(now: t0)
        controller.isComposerModalPresented = true
        let modalInputs = controller.inputs(
            preferenceEnabled: true,
            isCompactWidth: true,
            hasActiveSession: true,
            isSearchBarVisible: false,
            isFocused: false
        )
        let collapsedWhileModalOpen = controller.handleFocusOrDraftSettled(
            inputs: modalInputs,
            now: t0.addingTimeInterval(1.0)
        )
        #expect(!collapsedWhileModalOpen)
        #expect(!controller.isCollapsed(for: modalInputs))

        // Sub-threshold interactive scroll deltas must NOT publish `@Observable` invalidations.
        controller.isComposerModalPresented = false
        let idleInputs = controller.inputs(
            preferenceEnabled: true,
            isCompactWidth: true,
            hasActiveSession: true,
            isSearchBarVisible: false,
            isFocused: false
        )
        let didInvalidate = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = controller.isCollapsed(for: idleInputs)
        } onChange: {
            didInvalidate.withLock { $0 = true }
        }
        controller.beginDrag()
        let collapsedUnderThreshold = controller.recordDrag(
            delta: 12,
            userDragging: true,
            inputs: idleInputs,
            now: t0.addingTimeInterval(1.0)
        )
        #expect(!collapsedUnderThreshold)
        #expect(!didInvalidate.withLock { $0 })
    }

    @Test func chatMessageRowStateContextComputesMonotonicDayDividers() throws {
        let env = try makeIsolatedEnvironment(suite: "flp463-day-dividers")
        let store = env.activeStore
        let messages = [
            ChatMessage(
                id: "m1", chatJid: "ws:1", sender: "u", senderName: "U",
                content: "day 1", timestamp: "2026-12-28T09:00:00Z", isFromMe: false
            ),
            ChatMessage(
                id: "m2", chatJid: "ws:1", sender: "a", senderName: "A",
                content: "day 2", timestamp: "2026-12-29T10:00:00Z", isFromMe: true
            ),
            ChatMessage(
                id: "m3-stale", chatJid: "ws:1", sender: "a", senderName: "A",
                content: "stale update", timestamp: "2026-12-28T20:00:00Z", isFromMe: true
            ),
            ChatMessage(
                id: "m4", chatJid: "ws:1", sender: "u", senderName: "U",
                content: "day 3", timestamp: "2026-12-30T11:00:00Z", isFromMe: false
            ),
        ]

        let context = ChatMessageRowState.Context(store: store, scene: nil, messages: messages)
        #expect(context.state(for: messages[0]).dayDividerLabel != nil)
        #expect(context.state(for: messages[1]).dayDividerLabel != nil)
        // Stale older-day timestamp after day 2 must NOT get a backwards divider.
        #expect(context.state(for: messages[2]).dayDividerLabel == nil)
        #expect(context.state(for: messages[3]).dayDividerLabel != nil)
    }
}
