import Foundation
import HappyClawCore
import HappyClawKit
import SwiftUI
import WidgetKit

/// Visual mood for the HappyClaw Dynamic Island & Lock Screen avatar.
/// Strictly static (no repeating animations inside ActivityKit / WidgetKit extensions).
enum HCFleetAvatarMood: Equatable, Sendable {
    case needsYou
    case working
    case failed
    case done
    case idle
    case stale

    static func resolve(phase: HCFleetPhase, isStale: Bool) -> HCFleetAvatarMood {
        if isStale { return .stale }
        switch phase {
        case .needsYou: return .needsYou
        case .working: return .working
        case .failed: return .failed
        case .done: return .done
        case .idle: return .idle
        }
    }
}

/// Resolves the avatar appearance from inline state or `HCFleetAvatarLookCache` (≤ 4 KiB bounded read),
/// strictly returning the neutral default look whenever privacy redaction is active.
enum HCFleetAvatarLookResolver {
    static let defaultLook = HCFleetAvatarLook(
        style: HCAssistantIconStyle.classic.rawValue,
        accent: HCBrandAccentPreset.themeDefault.rawValue,
        scheme: HappyClawColorScheme.orange.rawValue
    )

    static func resolve(
        stateLook: HCFleetAvatarLook?,
        accountHash: String,
        allowPersonalizedLook: Bool,
        cache: HCFleetAvatarLookCache = .shared
    ) -> HCFleetAvatarLook {
        guard allowPersonalizedLook else {
            return defaultLook
        }
        if let stateLook {
            return stateLook
        }
        if let cachedWire = cache.look(forAccountHash: accountHash) {
            return HCFleetAvatarLook(wire: cachedWire)
        }
        return defaultLook
    }
}

/// The extension uses the same brand artwork for every resolved look.
struct HCFleetAvatarFace: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode
    let mood: HCFleetAvatarMood
    let size: CGFloat
    let showsBadge: Bool

    init(
        look _: HCFleetAvatarLook? = nil,
        mood: HCFleetAvatarMood,
        size: CGFloat,
        showsBadge: Bool = true
    ) {
        self.mood = mood
        self.size = size
        self.showsBadge = showsBadge
    }

    private var badgeDiameter: CGFloat {
        let d = max(10, size * 0.42)
        switch mood {
        case .working, .stale:
            return d * 0.62
        case .needsYou, .failed, .done:
            return d
        case .idle:
            return 0
        }
    }

    var body: some View {
        let hasBadge = showsBadge && size > 18 && mood != .idle
        let overhang = hasBadge ? size * 0.14 : 0
        let innerSize = size - overhang
        let cutoutDiameter = badgeDiameter + 3
        ZStack(alignment: .bottomTrailing) {
            Image("HappyClawMark")
                .resizable()
                .interpolation(.high)
                .widgetAccentedRenderingMode(.desaturated)
                .frame(width: innerSize, height: innerSize)
                .clipShape(RoundedRectangle(cornerRadius: innerSize * 0.24, style: .continuous))
                .saturation(mood == .stale ? 0 : 1)
                .opacity(mood == .stale ? 0.62 : 1)
                .frame(width: size, height: size, alignment: .topLeading)
                .overlay(alignment: .bottomTrailing) {
                    if hasBadge {
                        Circle()
                            .frame(width: cutoutDiameter, height: cutoutDiameter)
                            .offset(x: 1.5, y: 1.5)
                            .blendMode(.destinationOut)
                    }
                }
                .compositingGroup()

            if hasBadge {
                badge
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var badge: some View {
        let d = max(10, size * 0.42)
        switch mood {
        case .needsYou:
            circle(d, tone: HCFleetPalette.needsYou, symbol: HCFleetSymbol.needsYou)
        case .failed:
            circle(d, tone: HCFleetPalette.failed, symbol: "exclamationmark")
        case .working:
            circle(d * 0.62, tone: HCFleetPalette.working)
        case .done:
            circle(d, tone: HCFleetPalette.done, symbol: "checkmark")
        case .stale:
            circle(d * 0.62, tone: HCFleetPalette.neutral)
        case .idle:
            EmptyView()
        }
    }

    private func circle(_ diameter: CGFloat, tone: HCFleetPalette.Tone, symbol: String? = nil) -> some View {
        Circle()
            .fill(tone.dot(onDark: colorScheme == .dark || renderingMode != .fullColor))
            .frame(width: diameter, height: diameter)
            .overlay {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: diameter * 0.54, weight: .bold)) // hc-allow-fixed-font: fixed badge geometry
                        .foregroundStyle(.white)
                }
            }
            .widgetAccentable()
    }
}
