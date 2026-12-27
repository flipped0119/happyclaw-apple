import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit
import Observation

/// Foreground verification, programmatic jumps, re-pinning, and cancellation.
extension ChatScrollController {
    // MARK: - Foreground

    /// Checks a scrolled-up reader's viewport after background / App Lock. Rows on screen keep
    /// the position untouched; a blank viewport is re-materialized and re-anchored within the
    /// shared rebuild budget.
    public func verifyForegroundViewport() {
        cancelVerification()
        arbitrator.beginForegroundVerification()
        verifyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.verifyTask = nil
                    self.arbitrator.endForegroundVerification()
                }
            }
            await Task.yield()
            let maxAttempts = HCChatScrollPolicy.foregroundVerifyMaxAttempts
            for attempt in 0...maxAttempts {
                guard !Task.isCancelled, !self.isUserScrolling, !self.environment.messages().isEmpty,
                      self.gate.isSceneActive, !self.gate.isLocked, let adapter = self.adapter else { return }
                switch HCChatScrollPolicy.checkForegroundViewport(
                    hasVisibleRows: adapter.hasVisibleRows,
                    viewportOverlapsContent: adapter.viewportOverlapsContent,
                    canWait: attempt < maxAttempts
                ) {
                case .visible:
                    self.arbitrator.markViewportVisible()
                    return
                case .wait:
                    try? await self.clock.sleep(for: .milliseconds(HCChatScrollPolicy.foregroundVerifyIntervalMs))
                case .rebuild:
                    switch self.arbitrator.consumeVerificationRebuild() {
                    case .rebuildAndReanchor:
                        self.rebuild(reanchor: true)
                    case .settleAtBottomWithoutRebuild:
                        self.settleToBottomWithoutRebuild()
                    }
                    return
                }
            }
        }
    }

    // MARK: - Jumps and re-pin

    /// Jumps to a message on purpose: stop following new output (the counted jump button takes
    /// over) so no re-pin pulls the list back mid-animation.
    public func jump(to messageId: String, verifySearchMatch: Bool) {
        beginProgrammaticJump()
        adapter?.scrollTo(messageId, anchor: .center, animated: !environment.reduceMotion())
        jumpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(for: .milliseconds(Self.jumpSettleDelayMs))
            guard !Task.isCancelled else { return }
            guard verifySearchMatch, let adapter = self.adapter else {
                self.endProgrammaticJump()
                return
            }
            // Geometry callbacks are edge-triggered: if the animated jump landed in blank space,
            // retry once without animation instead of losing the match.
            switch HCChatScrollPolicy.resolvePostSearchJump(
                viewportOverlapsContent: adapter.viewportOverlapsContent,
                hasVisibleRows: adapter.hasVisibleRows,
                hasMessages: !self.environment.messages().isEmpty,
                isUserScrolling: self.isUserScrolling,
                hasTrailingNonMessageContent: self.environment.hasTrailingNonMessageContent()
            ) {
            case .keepPosition:
                self.endProgrammaticJump()
            case .retryTargetCenter:
                adapter.scrollTo(messageId, anchor: .center, animated: false)
                try? await self.clock.sleep(for: .milliseconds(Self.jumpRetrySettleDelayMs))
                guard !Task.isCancelled else { return }
                self.endProgrammaticJump()
                if self.isGeometryStranded, !self.isUserScrolling {
                    self.syncBottomState(distanceFromBottom: adapter.distanceFromBottom, isStranded: true)
                }
            }
        }
    }

    public func repinToBottom() {
        repinTask?.cancel()
        repinToken &+= 1
        let token = repinToken
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishRepin(token: token) }
            await Task.yield()
            while self.repinMayContinue(token) {
                self.adapter?.scrollToBottom(animated: false)
                try? await self.clock.sleep(for: .milliseconds(HCChatScrollPolicy.repinCheckIntervalMs))
                guard self.repinMayContinue(token), let adapter = self.adapter else { return }
                if let distance = adapter.distanceFromBottom {
                    let isStranded = adapter.viewportOverlapsContent == false
                    self.syncBottomState(distanceFromBottom: distance, isStranded: isStranded)
                    if !isStranded, distance <= HCChatScrollPolicy.followReArmThreshold {
                        self.repinBudget.reset()
                        return
                    }
                }
                guard self.repinBudget.consumeIfAllowed(contentHeight: adapter.measuredContentHeight ?? 1) else { return }
            }
        }
        // A task whose token was already superseded must not become the handle.
        if repinToken == token { repinTask = task } else { task.cancel() }
    }

    public func repinMayContinue(_ token: UInt64) -> Bool {
        !Task.isCancelled && repinToken == token && followLatch.isFollowing && !isUserScrolling
            && !placement.isSettlingToBottom && !isProgrammaticJump && !placement.isRestoringAnchor
    }

    /// Only the task that still owns the current token may clear the handle: a cancelled
    /// earlier task unwinding late must not drop a newer one.
    public func finishRepin(token: UInt64) {
        guard repinToken == token else { return }
        repinTask = nil
    }

    // MARK: - Cancellation

    public func cancelAll() {
        cancelPlacementWork(keepVerification: false)
        jumpTask?.cancel()
        jumpTask = nil
        endProgrammaticJump()
    }

    public func cancelPlacementWork(keepVerification: Bool) {
        if !keepVerification { cancelVerification() }
        placementTask?.cancel()
        placementTask = nil
        keyboardTask?.cancel()
        keyboardTask = nil
        repinToken &+= 1
        repinTask?.cancel()
        repinTask = nil
        placement.cancel()
    }

    public func cancelVerification() {
        verifyTask?.cancel()
        verifyTask = nil
        arbitrator.endForegroundVerification()
    }

    // MARK: - Reshaped tail

    /// A reader following the bottom stays there: land again after the reshaped rows lay out,
    /// with the settle pass that rebuilds a blank viewport. A reader in history keeps the spot,
    /// unless the reshape left the viewport past the content (blank), which is recovered.
    public func timelineReshaped() {
        guard placement.acceptsEvents(forActiveSession: environment.activeSessionKey()),
              hasSettledInitialScroll, !isUserScrolling,
              !environment.messages().isEmpty else { return }
        if followLatch.isFollowing {
            cancelPlacementWork(keepVerification: true)
            settleInitialScrollToBottom()
        } else if isGeometryStranded {
            perform(.recoverStranded)
        }
    }

    // MARK: - Surface rebuild

    /// Re-materializes a blank viewport and lands again: on the newest message, or on the
    /// reader's remembered row when `reanchor` is set. An engine that remounts lands on its
    /// `.mount` instead (see `ChatListViewportAdapter.rebuildSurface()`).
    public func rebuild(reanchor: Bool) {
        cancelPlacementWork(keepVerification: reanchor)
        if !reanchor { markFollowingBottom(clearUnseen: false) }
        noteRebuild()
        guard let adapter else { return }
        if adapter.rebuildSurface() {
            pendingRecoveryRemount = reanchor ? .anchor : .bottom
            return
        }
        landAfterRebuild(reanchor: reanchor)
    }

    public func landAfterRebuild(reanchor: Bool) {
        if reanchor {
            applyInitialPlacement()
        } else {
            settleInitialScrollToBottom()
        }
    }

    // MARK: - Older pages

    /// What a page load must still match when it lands to pin the reader's row.
    public struct PaginationTicket: Equatable {
        public let sessionKey: String?
        public let epoch: Int
    }

    public func beginPagination() -> PaginationTicket {
        PaginationTicket(sessionKey: mountedSessionKey, epoch: intentEpoch)
    }

    /// Pins `anchorId` after an older page landed, unless anything happened meanwhile: a user or
    /// placement intent, a session switch or remount, or the list following the bottom again.
    /// A stale load is dropped silently so it never pulls the list away from newer intent.
    public func finishPagination(_ ticket: PaginationTicket, anchorId: String) {
        guard ticket.sessionKey == mountedSessionKey,
              ticket.epoch == intentEpoch,
              !followLatch.isFollowing else { return }
        perform(.prependOlder(anchorId: anchorId))
    }

    /// 放出更早消息后，新插入的行还在排版、高度会变：下一拍和 80ms 后各再钉一次锚点。
    public func repinAfterPrepend(_ anchorId: String) {
        let epoch = intentEpoch, sessionKey = mountedSessionKey
        Task { @MainActor [weak self] in
            for delay in [0, 80] {
                if delay > 0 { try? await self?.clock.sleep(for: .milliseconds(delay)) } else { await Task.yield() }
                guard let self, !Task.isCancelled, self.intentEpoch == epoch, self.mountedSessionKey == sessionKey,
                      !self.isUserScrolling, !self.followLatch.isFollowing else { return }
                self.adapter?.scrollTo(anchorId, anchor: .top, animated: false)
            }
        }
    }
}

/// What the controller needs to know about the conversation, read when it is needed.
@MainActor
public struct ChatScrollEnvironment {
    public var messages: () -> [ChatMessage]
    public var activeSessionKey: () -> String?
    /// A live turn or an inline error sits below the last message.
    public var hasTrailingNonMessageContent: () -> Bool
    public var isStreaming: () -> Bool
    public var initialPlacement: (_ sessionKey: String) -> HCChatScrollPolicy.InitialPlacement
    public var rememberAnchor: (_ messageId: String?, _ sessionKey: String) -> Void
    public var messagesForSession: (_ sessionKey: String) -> [ChatMessage]
    public var reduceMotion: () -> Bool
    /// macOS trackpads coast to rest through an idle phase; iOS reports deceleration explicitly.
    public var allowsIdleDeceleration = false

    public init(
        messages: @escaping () -> [ChatMessage],
        activeSessionKey: @escaping () -> String?,
        hasTrailingNonMessageContent: @escaping () -> Bool,
        isStreaming: @escaping () -> Bool,
        initialPlacement: @escaping (_ sessionKey: String) -> HCChatScrollPolicy.InitialPlacement,
        rememberAnchor: @escaping (_ messageId: String?, _ sessionKey: String) -> Void,
        messagesForSession: @escaping (_ sessionKey: String) -> [ChatMessage],
        reduceMotion: @escaping () -> Bool,
        allowsIdleDeceleration: Bool = false
    ) {
        self.messages = messages
        self.activeSessionKey = activeSessionKey
        self.hasTrailingNonMessageContent = hasTrailingNonMessageContent
        self.isStreaming = isStreaming
        self.initialPlacement = initialPlacement
        self.rememberAnchor = rememberAnchor
        self.messagesForSession = messagesForSession
        self.reduceMotion = reduceMotion
        self.allowsIdleDeceleration = allowsIdleDeceleration
    }

    public static let inert = ChatScrollEnvironment(
        messages: { [] },
        activeSessionKey: { nil },
        hasTrailingNonMessageContent: { false },
        isStreaming: { false },
        initialPlacement: { _ in .bottom },
        rememberAnchor: { _, _ in },
        messagesForSession: { _ in [] },
        reduceMotion: { false }
    )
}
