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
        isSoftwareKeyboardVisible: Bool = false,
        isStreaming: Bool,
        isStopping: Bool = false,
        hasDraft: Bool,
        isSteerMode: Bool = false
    ) -> Layout {
        let activeRun = isStreaming || isStopping
        let crowded = isCompactWidth && activeRun && hasDraft
        // Show the restrained borderless dismiss-keyboard glyph ONLY while a software keyboard is
        // actually covering the composer, and yield on compact widths whenever the follow-up pill
        // or stop button is present so Duo outer-screen model names and queued pills never clip.
        let showsDismissKeyboard = isSoftwareKeyboardVisible
            && !(isCompactWidth && (activeRun || isSteerMode))
        return Layout(
            showsDismissKeyboardButton: showsDismissKeyboard,
            modelControlStyle: crowded ? .compact : .regular,
            showsEffortControl: !crowded,
            stopButtonStyle: !activeRun ? .hidden : (hasDraft ? .secondaryOutlined : .prominent),
            sendButtonGlyph: isStreaming && hasDraft && isSteerMode ? .steerBolt : .arrowUp,
            actionButtonSpacing: activeRun && hasDraft ? dualActionMinimumSpacing : 0
        )
    }
}

/// Pure downward-swipe threshold policy for dismissing the software keyboard from the composer card.
public enum HCComposerSwipeDismissPolicy {
    public static let minimumVerticalDistance: CGFloat = 28
    public static let minimumPredictedVerticalDistance: CGFloat = 56
    public static let maxHorizontalToVerticalRatio: CGFloat = 0.75

    public static func shouldDismiss(
        translation: CGSize,
        predictedEndTranslation: CGSize,
        isKeyboardActive: Bool
    ) -> Bool {
        guard isKeyboardActive else { return false }
        let dy = translation.height
        let dx = abs(translation.width)
        guard dy > 0, dx <= dy * maxHorizontalToVerticalRatio else { return false }
        return dy >= minimumVerticalDistance
            || predictedEndTranslation.height >= minimumPredictedVerticalDistance
    }
}
