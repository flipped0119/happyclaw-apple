import Foundation
#if canImport(GameController)
import GameController
#endif

extension HCComposerFocusPolicy {
    /// Pure helper for hardware keyboard detection across Mac Catalyst, iOS Apps on Mac (`isiOSAppOnMac`),
    /// and iPad/iPhone `GCKeyboard.coalesced`.
    public static func isHardwareKeyboardAttached(
        isMacCatalyst: Bool,
        isiOSAppOnMac: Bool,
        hasCoalescedGameControllerKeyboard: Bool
    ) -> Bool {
        isMacCatalyst || isiOSAppOnMac || hasCoalescedGameControllerKeyboard
    }

    /// Whether a physical keyboard is connected.
    @MainActor public static var hardwareKeyboardAttached: Bool {
        #if targetEnvironment(macCatalyst)
        let isMacCatalyst = true
        #else
        let isMacCatalyst = false
        #endif
        let isiOSAppOnMac = ProcessInfo.processInfo.isiOSAppOnMac
        #if canImport(GameController)
        let hasGCKeyboard = GCKeyboard.coalesced != nil
        #else
        let hasGCKeyboard = false
        #endif
        return isHardwareKeyboardAttached(
            isMacCatalyst: isMacCatalyst,
            isiOSAppOnMac: isiOSAppOnMac,
            hasCoalescedGameControllerKeyboard: hasGCKeyboard
        )
    }
}
