import SwiftUI
import HappyClawDesignSystem

/// What the chat surface shows while a conversation opens.
///
/// A session with nothing known yet renders the loading placeholder; its first page then replaces
/// that placeholder wholesale. The scroll surface is keyed by this phase so the list that holds the
/// messages is a fresh `ScrollView`: `.defaultScrollAnchor(.bottom, for: .initialOffset)` lands it on
/// the newest message natively. Reusing the placeholder's surface would leave the newest message to
/// `scrollTo` across dozens of unmeasured `LazyVStack` rows, which on a device can strand the viewport
/// outside the content (a blank page until stranded-viewport recovery rebuilds it).
public enum ChatOpeningPhase: String, Equatable {
    /// Nothing known yet and a load is running: show the placeholder (a live turn that starts
    /// meanwhile is shown instead; the list checks that).
    case loading
    /// Messages, a live turn, or the empty-conversation hero.
    case content

    public static func resolve(isLoading: Bool, hasMessages: Bool) -> ChatOpeningPhase {
        isLoading && !hasMessages ? .loading : .content
    }

    /// Identity of the scroll surface: one per session, recovery remount, opening phase and
    /// list engine (the Mac table takes over from the SwiftUI list once a conversation has rows).
    public static func surfaceIdentity(
        sessionKey: String?,
        surfaceToken: Int,
        phase: ChatOpeningPhase,
        engine: HCChatListEngine = .swiftUI
    ) -> String {
        let base = "\(sessionKey ?? "no-session")#\(surfaceToken)#\(phase.rawValue)"
        return engine == .swiftUI ? base : base + "#" + engine.rawValue
    }
}

/// Conversation-shaped placeholder shown while a session's first page loads, so the first frame
/// is never an empty page with a small spinner.
public struct ChatLoadingPlaceholder: View {
    @Environment(\.hcPalette) private var palette

    public init() {}

    private static let rows: [(fromMe: Bool, widths: [CGFloat])] = [
        (true, [0.55]),
        (false, [0.92, 0.86, 0.6]),
        (true, [0.4]),
        (false, [0.88, 0.95, 0.72, 0.5]),
    ]

    public var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            ForEach(Self.rows.indices, id: \.self) { index in
                let row = Self.rows[index]
                VStack(alignment: row.fromMe ? .trailing : .leading, spacing: 8) {
                    ForEach(row.widths.indices, id: \.self) { line in
                        GeometryReader { proxy in
                            RoundedRectangle(cornerRadius: 6)
                                .fill(palette.textSecondary.opacity(0.14))
                                .frame(width: proxy.size.width * row.widths[line])
                                .frame(maxWidth: .infinity, alignment: row.fromMe ? .trailing : .leading)
                        }
                        .frame(height: 12)
                    }
                }
                .frame(maxWidth: .infinity, alignment: row.fromMe ? .trailing : .leading)
            }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在加载会话消息…")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.top, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载会话消息")
    }
}
