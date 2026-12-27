import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// Type and container of the reply's process views (thinking, steps, turn trace).
///
/// On the Mac the system text styles are 2–4pt smaller than on iOS (caption is 10pt) while the
/// reply prose stays 16pt, so the process text read as fine print next to it; and each block was a
/// bordered card nested in the reply. The Mac keeps the iOS proportions (caption ≈ ¾ of prose) and
/// draws a process block as text behind a thin leading rule, so the reply reads as one column.
public enum ChatTraceStyle {
    /// Process text and headers (iOS caption, 12pt; Mac callout, 12pt).
    public static var caption: Font { HCPlatform.isMac ? .callout : .caption }
    /// Secondary process text (iOS caption2, 11pt; Mac subheadline, 11pt).
    public static var caption2: Font { HCPlatform.isMac ? .subheadline : .caption2 }
    /// Lines of thinking shown while the block is collapsed.
    public static var collapsedThinkingLines: Int { HCPlatform.isMac ? 2 : 4 }
    /// Character ceiling for the collapsed live thinking preview so later deltas stay byte-identical.
    public static var collapsedThinkingMaxCharacters: Int { HCPlatform.isMac ? 360 : 600 }

    public static func usesFlatContainer(isMac: Bool) -> Bool { isMac }
}

private struct ChatTraceContainer: ViewModifier {
    @Environment(\.hcPalette) private var palette
    let highlighted: Bool
    let translucent: Bool
    let horizontal: CGFloat
    let top: CGFloat
    let bottom: CGFloat

    func body(content: Content) -> some View {
        if ChatTraceStyle.usesFlatContainer(isMac: HCPlatform.isMac) {
            // Mac: only the leading inset and the space under an expanded block apply (no card edges).
            content
                .padding(.leading, 12)
                .padding(.vertical, 2)
                .padding(.bottom, bottom > 0 ? 4 : 0)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(highlighted ? palette.accent.opacity(0.6) : palette.border)
                        .frame(width: 2)
                }
        } else {
            content
                .padding(.horizontal, horizontal)
                .padding(.top, top)
                .padding(.bottom, bottom)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(translucent ? palette.surface.opacity(palette.isDark ? 0.9 : 0.96) : palette.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    highlighted ? palette.accent.opacity(0.45) : palette.border.opacity(0.75),
                                    lineWidth: highlighted ? 1.0 : 0.7
                                )
                        )
                )
        }
    }
}

extension View {
    /// Card on iOS, a leading rule on the Mac (see `ChatTraceStyle`).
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
