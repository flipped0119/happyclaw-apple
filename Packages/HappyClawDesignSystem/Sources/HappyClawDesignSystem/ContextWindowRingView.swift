import SwiftUI

/// Compact 30pt circular context-window ring indicator with 44pt invisible tap target
/// and an interactive popover showing exact token utilization (adapted from Hermex
/// `ContextWindowIndicatorView`, MIT).
public struct HCContextWindowRingView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let percentage: Double
    public let usedTokens: Int?
    public let contextWindow: Int?
    public let onOpenInspector: () -> Void
    public let onResetContext: (() -> Void)?

    @State private var showPopover = false

    private let ringSize: CGFloat = 28

    public init(
        percentage: Double,
        usedTokens: Int? = nil,
        contextWindow: Int? = nil,
        onOpenInspector: @escaping () -> Void,
        onResetContext: (() -> Void)? = nil
    ) {
        self.percentage = percentage
        self.usedTokens = usedTokens
        self.contextWindow = contextWindow
        self.onOpenInspector = onOpenInspector
        self.onResetContext = onResetContext
    }

    private var normalizedFraction: CGFloat {
        let clamped = max(0, min(100, percentage))
        return CGFloat(clamped / 100.0)
    }

    private var progressColor: Color {
        if percentage >= 90 { return palette.danger }
        if percentage >= 75 { return palette.warning }
        return palette.accent
    }

    private var trackColor: Color {
        palette.isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.11)
    }

    private var intPercent: Int {
        Int(percentage.rounded())
    }

    public var body: some View {
        Button {
            HCHaptics.light()
            showPopover = true
        } label: {
            ZStack {
                Circle()
                    .stroke(trackColor, lineWidth: 2.75)
                    .frame(width: ringSize, height: ringSize)

                Circle()
                    .trim(from: 0, to: normalizedFraction)
                    .stroke(
                        progressColor,
                        style: StrokeStyle(lineWidth: 2.75, lineCap: .round)
                    )
                    .frame(width: ringSize, height: ringSize)
                    .rotationEffect(.degrees(-90))
                    .animation(
                        HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion),
                        value: normalizedFraction
                    )

                Text("\(intPercent)")
                    .hcScaledFont(size: 9, weight: .bold, design: .monospaced)
                    .foregroundStyle(palette.textPrimary)
                    .hcNumericTransition()
            }
            .frame(width: 36, height: 36)
            .contentShape(Circle())
        }
        .buttonStyle(HCTactileButtonStyle(.icon))
        .accessibilityLabel("上下文用量 \(intPercent)%")
        .popover(isPresented: $showPopover) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .foregroundStyle(progressColor)
                    Text("上下文窗口占用")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer(minLength: 12)
                    Text("\(intPercent)%")
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(progressColor)
                }

                ProgressView(value: Double(normalizedFraction))
                    .tint(progressColor)

                if let usedTokens, let contextWindow, contextWindow > 0 {
                    HStack {
                        Text("已使用")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(formatTokens(usedTokens)) / \(formatTokens(contextWindow))")
                            .monospacedDigit()
                            .foregroundStyle(palette.textPrimary)
                    }
                    .font(.caption)
                }

                Divider()

                HStack(spacing: 10) {
                    Button {
                        showPopover = false
                        onOpenInspector()
                    } label: {
                        Label("会话详情", systemImage: "sidebar.right")
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    if let onResetContext {
                        Button(role: .destructive) {
                            showPopover = false
                            HCHaptics.warning()
                            onResetContext()
                        } label: {
                            Label("清空上下文", systemImage: "arrow.counterclockwise")
                                .font(.caption.weight(.medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(16)
            .frame(minWidth: 250)
            .presentationCompactAdaptation(.popover)
        }
    }

    private func formatTokens(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: "%.2fM", Double(value) / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fK", Double(value) / 1_000)
        }
        return "\(value)"
    }
}
