import SwiftUI
import HappyClawDesignSystem

/// 44pt glass icon used by the lightbox top bar.
public struct HCLightboxIconLabel: View {
    public let systemName: String

    public init(systemName: String) {
        self.systemName = systemName
    }

    public var body: some View {
        Image(systemName: systemName)
            .hcFont(.body, weight: .semibold)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
            .foregroundStyle(.white)
            .frame(width: HCLightboxLayout.buttonSize, height: HCLightboxLayout.buttonSize)
            .contentShape(Circle())
            .hcLiquidGlass(in: Circle(), interactive: true)
    }
}

public enum HCLightboxLayout {
    /// Minimum tap target; the bar sits below the safe area, never in the status bar / Dynamic Island.
    public static let buttonSize: CGFloat = 44
    public static let barPadding: CGFloat = 12
    /// How long the "loaded original" pill stays before fading.
    public static let doneStatusSeconds: Double = 2.5
    public static let pageIndicatorIdentifier = "hc-lightbox-page-indicator"
}

/// Text shown in the bottom pill of an image viewer.
public enum HCLightboxStatus: Equatable, Sendable {
    case loading(String)
    /// Brief confirmation; fades after `HCLightboxLayout.doneStatusSeconds`.
    case done(String)
    /// Persistent caption (Markdown alt text).
    case caption(String)

    public var text: String {
        switch self {
        case .loading(let t), .done(let t), .caption(let t): t
        }
    }

    public var fadesOut: Bool { if case .done = self { true } else { false } }
}

private struct HCLightboxChrome<Actions: View>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let status: HCLightboxStatus?
    let pageIndicator: String?
    let dismiss: () -> Void
    @ViewBuilder let actions: () -> Actions
    @State private var visibleStatus: HCLightboxStatus?

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                HCGlassEffectGroup(spacing: 10) {
                    HStack(spacing: 10) {
                        Button(action: dismiss) { HCLightboxIconLabel(systemName: "xmark") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭图片预览")
                            .keyboardShortcut(.cancelAction)
                        if let pageIndicator, !pageIndicator.isEmpty {
                            Text(pageIndicator)
                                .hcFont(.meta, weight: .semibold)
                                .monospacedDigit()
                                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(minHeight: 36)
                                .hcLiquidGlass(in: Capsule(), interactive: false)
                                .contentTransition(.numericText())
                                .accessibilityIdentifier(HCLightboxLayout.pageIndicatorIdentifier)
                                .accessibilityLabel("图片 \(pageIndicator)")
                        }
                        Spacer(minLength: 8)
                        actions()
                    }
                }
                .padding(.horizontal, HCLightboxLayout.barPadding)
                .padding(.vertical, 8)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ZStack {
                    if let visibleStatus {
                        HStack(spacing: 8) {
                            switch visibleStatus {
                            case .loading: ProgressView().controlSize(.small).tint(.white)
                            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            case .caption: EmptyView()
                            }
                            Text(visibleStatus.text)
                                .hcFont(.meta, weight: .medium)
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .hcLiquidGlass(in: Capsule(), interactive: false)
                        .transition(.opacity)
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.bottom, 12)
                .padding(.horizontal, 24)
            }
            .environment(\.colorScheme, .dark)
            .onAppear { visibleStatus = status }
            .task(id: status) {
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) { visibleStatus = status }
                guard let status, status.fadesOut else { return }
                try? await Task.sleep(for: .seconds(HCLightboxLayout.doneStatusSeconds))
                guard !Task.isCancelled else { return }
                withAnimation(HCMotion.resolve(HCMotion.zoom, reduceMotion: reduceMotion)) { visibleStatus = nil }
            }
    }
}

extension View {
    /// Full-screen image viewer chrome: a close button, optional multi-image page pill, and actions
    /// as 44pt glass buttons below the safe area, plus a status pill above the bottom safe area.
    public func hcLightboxChrome<Actions: View>(
        status: HCLightboxStatus?,
        pageIndicator: String? = nil,
        dismiss: @escaping () -> Void,
        @ViewBuilder actions: @escaping () -> Actions
    ) -> some View {
        modifier(HCLightboxChrome(status: status, pageIndicator: pageIndicator, dismiss: dismiss, actions: actions))
    }
}
