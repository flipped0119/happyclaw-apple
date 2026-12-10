import SwiftUI
import HappyClawCore

/// Physical press-compression button style with variant-tuned spring scales and
/// guaranteed 44pt iOS tap targets (adapted from Hermex `ChatTactileButtonStyle`
/// & Scarf `ScarfPrimaryButton`, MIT).
public struct HCTactileButtonStyle: ButtonStyle {
    public enum Variant: Sendable {
        case icon
        case capsule
        case card
        case thumbnail

        var pressedScale: CGFloat {
            switch self {
            case .icon: return 0.94
            case .capsule: return 0.972
            case .card: return 0.985
            case .thumbnail: return 0.978
            }
        }

        var pressedOpacity: Double {
            switch self {
            case .icon: return 0.92
            case .capsule, .card, .thumbnail: return 0.95
            }
        }

        var pressAnimation: Animation {
            switch self {
            case .icon: return HCMotion.tactileIcon
            case .capsule, .card, .thumbnail: return HCMotion.tactilePress
            }
        }
    }

    let variant: Variant
    let enforceMinimumHitTarget: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    public init(_ variant: Variant = .capsule, enforceMinimumHitTarget: Bool = true) {
        self.variant = variant
        self.enforceMinimumHitTarget = enforceMinimumHitTarget
    }

    public func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        configuration.label
            .contentShape(HCExpandedHitShape(minimum: enforceMinimumHitTarget ? 44 : 0))
            .scaleEffect(pressed && !reduceMotion ? variant.pressedScale : 1.0)
            .opacity(isEnabled ? (pressed ? variant.pressedOpacity : 1.0) : 0.45)
            .animation(
                reduceMotion ? nil : variant.pressAnimation,
                value: pressed
            )
    }
}

public extension View {
    /// Compact developer-tool list row density (adapted from Scarf `ListDensity`, MIT):
    /// tighter vertical padding while preserving Apple HIG's 44pt minimum hit target.
    func hcCompactListRow() -> some View {
        self
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .contentShape(Rectangle())
            .frame(minHeight: 44)
    }

    /// Tighten default SwiftUI List row heights across multi-row management lists.
    func hcListDensity() -> some View {
        self
            .environment(\.defaultMinListRowHeight, 40)
    }
}

private struct HCExpandedHitShape: Shape {
    let minimum: CGFloat
    func path(in rect: CGRect) -> Path { Path(HCMinimumHitTarget.rect(for: rect, minimum: minimum)) }
}
