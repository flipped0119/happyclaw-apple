import SwiftUI

public extension View {
    /// A `Menu` whose label draws only itself on macOS, where the default menu style adds a
    /// rounded button background and a disclosure arrow. Use for icon or text labels that already
    /// carry their own shape, such as the composer's `+` disc and effort chip. iOS menus are
    /// already borderless, and `.plain` there would change the press highlight and the glass
    /// morph from the label, so it is a no-op.
    @ViewBuilder
    func hcQuietMenu() -> some View {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
        #else
        self
        #endif
    }
}
