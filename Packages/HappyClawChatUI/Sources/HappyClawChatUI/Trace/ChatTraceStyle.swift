import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// Type and container of the reply's process views (thinking, steps, turn trace).
///
/// Both iOS and macOS draw process disclosures as frameless muted rows with a subtle 2pt leading
/// vertical quote bar for expanded detail, keeping the reply unified as a single calm reading column.
public enum ChatTraceStyle {
    /// Process text and headers (iOS caption, 12pt; Mac callout, 12pt).
    public static var caption: Font { HCPlatform.isMac ? .callout : .caption }
    /// Secondary process text (iOS caption2, 11pt; Mac subheadline, 11pt).
    public static var caption2: Font { HCPlatform.isMac ? .subheadline : .caption2 }
    /// Lines of thinking shown while the block is collapsed.
    public static var collapsedThinkingLines: Int { HCPlatform.isMac ? 2 : 4 }
    /// Character ceiling for the collapsed live thinking preview so later deltas stay byte-identical.
    public static var collapsedThinkingMaxCharacters: Int { HCPlatform.isMac ? 360 : 600 }

    public static func usesFlatContainer(isMac: Bool) -> Bool { true }
}

private struct ChatTraceQuoteBar: ViewModifier {
    @Environment(\.hcPalette) private var palette
    let highlighted: Bool

    func body(content: Content) -> some View {
        content
            .padding(.leading, 12)
            .padding(.vertical, 2)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(highlighted ? palette.accent.opacity(0.55) : palette.border.opacity(0.75))
                    .frame(width: 2)
            }
    }
}

private struct ChatTraceContainer: ViewModifier {
    @Environment(\.hcPalette) private var palette
    let highlighted: Bool
    let translucent: Bool
    let horizontal: CGFloat
    let top: CGFloat
    let bottom: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(.leading, 12)
            .padding(.vertical, 2)
            .padding(.bottom, bottom > 0 ? 4 : 0)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(highlighted ? palette.accent.opacity(0.55) : palette.border.opacity(0.75))
                    .frame(width: 2)
            }
    }
}

extension View {
    /// Subtle 2pt leading vertical quote bar for expanded thinking and execution trace details.
    public func chatTraceQuoteBar(highlighted: Bool = false) -> some View {
        modifier(ChatTraceQuoteBar(highlighted: highlighted))
    }

    /// Frameless leading-rule container for process trace content (see `ChatTraceStyle`).
    public func chatTraceContainer(highlighted: Bool = false, translucent: Bool = false, horizontal: CGFloat = 11, top: CGFloat = 11, bottom: CGFloat = 11) -> some View {
        modifier(ChatTraceContainer(highlighted: highlighted, translucent: translucent, horizontal: horizontal, top: top, bottom: bottom))
    }
}

extension View {
    /// Applies toolbar items while hoisting `#available` out of `@ToolbarContentBuilder`.
    /// Using `if #available` inside `@ToolbarContentBuilder` emits
    /// `ToolbarContentBuilder.buildLimitedAvailability`, whose opaque type descriptor is
    /// unexported in Xcode 27.2 Release `-O` SwiftPM linking on `.macOS(.v15)` targets.
    /// Mac: no shared glass capsule behind the items (plain glyphs, as in Mail and NetNewsWire).
    @ViewBuilder
    public func hcToolbar<Content: ToolbarContent>(
        plainGlyphsOnMac: Bool = false,
        @ToolbarContentBuilder content: () -> Content
    ) -> some View {
        if plainGlyphsOnMac, #available(iOS 26, macOS 26, *), HCPlatform.isMac {
            self.toolbar {
                content().sharedBackgroundVisibility(.hidden)
            }
        } else {
            self.toolbar(content: content)
        }
    }
}
