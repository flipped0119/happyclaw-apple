import Foundation
import SwiftUI
import HappyClawDesignSystem
import HappyClawKit
import HappyClawCore

/// Keeps a tapped row in place while its disclosure expands or collapses (adapted from nwverse/persona
/// `ChatPin` and Hermex `ChatScrollPolicy`, MIT). The list normally anchors size changes to the bottom so
/// a following reader stays on the newest message; during a disclosure that would push the tapped row up
/// or down under the finger. `hold()` drops the size-change anchor for the length of the animation, so
/// content grows below the row instead.
@MainActor
@Observable
public final class ChatRowPin {
    public static let settleDuration: Duration = .milliseconds(350)

    public private(set) var isSettling = false
    @ObservationIgnored private var generation = 0
    /// Stops the list following the bottom (set by the chat page: `scroll.perform(.reading)`).
    @ObservationIgnored public var stopFollowingBottom: @MainActor () -> Void = {}

    public init() {}

    /// `hold()` for a disclosure the reader opens to read (a long code block): the list also stops
    /// following the bottom, or once the hold ended it would scroll the reader to the end of what
    /// just expanded.
    public func holdForDisclosure() {
        stopFollowingBottom()
        hold()
    }

    public func hold() {
        generation += 1
        let mine = generation
        isSettling = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.settleDuration)
            guard let self, self.generation == mine else { return }
            self.isSettling = false
        }
    }
}

extension EnvironmentValues {
    @Entry public var chatRowPin: ChatRowPin?
}

/// Which rows enter with `HCMotion.freshRowTransition`: rows appended at the tail of the session that was
/// already on screen, stamped within the last `window`. History, pagination (rows added at the head),
/// session switches and the first render of a session all appear without motion.
public struct ChatFreshRows: Equatable {
    public static let window: TimeInterval = 3

    public private(set) var sessionKey: String?
    public private(set) var known: Set<String> = []

    public init() {}

    /// Records what is on screen now; call after each change of the rendered ids.
    public mutating func observe(_ ids: [String], sessionKey: String?) {
        if sessionKey != self.sessionKey {
            self.sessionKey = sessionKey
            known = Set(ids)
        } else {
            known.formUnion(ids)
        }
    }

    /// The row keys (`ChatRowKeys`) of the new tail rows of `rendered` that should animate in:
    /// the unbroken run of unseen rows at the end, each pending or stamped within `window`.
    /// Keyed by `ChatRowKeys` (`sendKey`) so replacing an optimistic bubble with its persisted
    /// server row never triggers a second entrance animation (Alma PM-364).
    public func freshIds<Messages: BidirectionalCollection<ChatMessage>>(
        in rendered: Messages, sessionKey: String?, isPending: (String) -> Bool, now: Date = Date()
    ) -> Set<String> {
        freshIds(in: ChatRowKeys.keyed(rendered), sessionKey: sessionKey, isPending: isPending, now: now)
    }

    public func freshIds<Keyed: BidirectionalCollection<KeyedChatMessage>>(
        in keyed: Keyed, sessionKey: String?, isPending: (String) -> Bool, now: Date = Date()
    ) -> Set<String> {
        guard sessionKey == self.sessionKey, !known.isEmpty else { return [] }
        var fresh: Set<String> = []
        for row in keyed.reversed() {
            let message = row.message
            guard !known.contains(row.id) && !known.contains(message.id) else { break }
            let recent = isPending(message.id)
                || Self.parse(message.displayTimestamp).map { now.timeIntervalSince($0) <= Self.window } ?? false
            if recent { fresh.insert(row.id) }
        }
        return fresh
    }

    public static func parse(_ value: String) -> Date? {
        HCISO8601.date(from: value)
    }
}

/// "发送中…" that only appears when a send takes noticeably long, so a fast send never flashes it.
public struct DelayedSendingIndicator: View {
    public static let delay: Duration = .milliseconds(600)
    @State private var visible = false

    public init() {}

    public var body: some View {
        HStack(spacing: 6) {
            if visible {
                ProgressView().controlSize(.small)
                Text("发送中…").font(.caption)
            }
        }
        .task {
            try? await Task.sleep(for: Self.delay)
            visible = true
        }
    }
}
