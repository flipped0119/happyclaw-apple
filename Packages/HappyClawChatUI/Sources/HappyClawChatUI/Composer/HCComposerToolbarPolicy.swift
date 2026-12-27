import CoreGraphics

public enum HCComposerToolbarPolicy {
    public enum StopButtonStyle: Equatable, Sendable {
        case hidden, prominent, secondaryOutlined
    }

    public enum SendButtonGlyph: Equatable, Sendable {
        case arrowUp, steerBolt

        public var systemImage: String {
            switch self {
            case .arrowUp: "arrow.up"
            case .steerBolt: "bolt.fill"
            }
        }
    }

    public enum ModelControlStyle: Equatable, Sendable {
        case regular, compact
    }

    public struct Layout: Equatable, Sendable {
        public let showsDismissKeyboardButton: Bool
        public let modelControlStyle: ModelControlStyle
        public let showsEffortControl: Bool
        public let stopButtonStyle: StopButtonStyle
        public let sendButtonGlyph: SendButtonGlyph
        public let actionButtonSpacing: CGFloat

        public var isCompactModelControl: Bool { modelControlStyle == .compact }
    }

    public static let dualActionMinimumSpacing: CGFloat = 8

    public static func resolve(
        isCompactWidth: Bool,
        isKeyboardActive: Bool,
        isStreaming: Bool,
        isStopping: Bool = false,
        hasDraft: Bool,
        isSteerMode: Bool = false
    ) -> Layout {
        let activeRun = isStreaming || isStopping
        let crowded = isCompactWidth && activeRun && hasDraft
        return Layout(
            showsDismissKeyboardButton: isKeyboardActive && !crowded,
            modelControlStyle: crowded ? .compact : .regular,
            showsEffortControl: !crowded,
            stopButtonStyle: !activeRun ? .hidden : (hasDraft ? .secondaryOutlined : .prominent),
            sendButtonGlyph: isStreaming && hasDraft && isSteerMode ? .steerBolt : .arrowUp,
            actionButtonSpacing: activeRun && hasDraft ? dualActionMinimumSpacing : 0
        )
    }
}
