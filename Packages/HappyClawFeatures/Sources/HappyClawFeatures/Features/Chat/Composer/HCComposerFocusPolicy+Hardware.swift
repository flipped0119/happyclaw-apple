import Foundation
#if canImport(GameController)
import GameController
#endif

extension HCComposerFocusPolicy {
    /// Whether a physical keyboard is connected.
    @MainActor static var hardwareKeyboardAttached: Bool {
        #if os(macOS) || targetEnvironment(macCatalyst)
        return true
        #elseif canImport(GameController)
        return GCKeyboard.coalesced != nil
        #else
        return false
        #endif
    }
}
