import SwiftUI
import HappyClawCore
import HappyClawDesignTokens

// MARK: - Telegram macOS 26 Style Semantic Rounded-Square Icon

/// High-clarity 28×28 continuous rounded-square icon modeled after Telegram macOS Settings rows,
/// giving each settings/platform category instant visual scannability.
public struct HCTelegramSettingsIcon: View {
    public let systemName: String
    public let color: Color
    public let size: CGFloat

    public init(systemName: String, color: Color, size: CGFloat = 28) {
        self.systemName = systemName
        self.color = color
        self.size = size
    }

    public var body: some View {
        let radius = size * 0.26
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [color.opacity(0.92), color],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.6)
                )
            Image(systemName: systemName)
                .font(.system(size: size * 0.50, weight: .semibold)) // hc-allow-fixed-font: glyph scales with its container
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .shadow(color: color.opacity(0.22), radius: 3, y: 1)
    }
}

// MARK: - Telegram-Style Hover & Pill-Selected Row Container (macOS / iPad Trackpad / Duo)

public struct HCTelegramSelectableRow<Content: View>: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let isSelected: Bool
    public let cornerRadius: CGFloat
    public let verticalPadding: CGFloat
    public let action: () -> Void
    @ViewBuilder public let content: () -> Content

    @State private var isHovered = false

    public init(
        isSelected: Bool,
        cornerRadius: CGFloat = 10,
        verticalPadding: CGFloat = 8,
        action: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isSelected = isSelected
        self.cornerRadius = cornerRadius
        self.verticalPadding = verticalPadding
        self.action = action
        self.content = content
    }

    public var body: some View {
        Button(action: action) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, verticalPadding)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(backgroundColor)
                )
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                isHovered = hovering
            }
        }
    }

    private var backgroundColor: Color {
        if isSelected {
            return palette.accent.opacity(palette.isDark ? 0.24 : 0.14)
        }
        if isHovered {
            return palette.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)
        }
        return Color.clear
    }
}

// MARK: - Sidebar Tab Item Model

public struct HCGlassTabItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let systemImage: String
    public let hasBadgeDot: Bool

    public init(id: String, title: String, systemImage: String, hasBadgeDot: Bool = false) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.hasBadgeDot = hasBadgeDot
    }
}

// MARK: - Subtle Pulsing Activity Dot

public struct HCLivePulseDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hcScenePhase) private var scenePhase
    public let color: Color
    public let size: CGFloat

    public init(color: Color, size: CGFloat = 7) {
        self.color = color
        self.size = size
    }

    public var body: some View {
        ZStack {
            if HCAmbientAnimationGate.shouldAnimate(isActive: true, reduceMotion: reduceMotion, scenePhase: scenePhase) {
                PhaseAnimator([false, true]) { pulsing in
                    Circle()
                        .fill(color.opacity(pulsing ? 0.34 : 0.14))
                        .frame(width: size + 5, height: size + 5)
                        .scaleEffect(pulsing ? 1.14 : 0.88)
                } animation: { _ in
                    HCMotion.ambientDotPulse
                }
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: size + 6, height: size + 6)
        .transaction { $0.animation = nil }
    }
}
