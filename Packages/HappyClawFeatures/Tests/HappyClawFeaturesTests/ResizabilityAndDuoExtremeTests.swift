import CoreGraphics
import Foundation
import SwiftUI
import Testing
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatureSupport
@testable import HappyClawFeatures
#if canImport(UIKit)
import UIKit
#endif

@Suite("Extreme resizability & iPhone Duo / iPad multi-window policy regressions")
struct ResizabilityAndDuoExtremeTests {
    // MARK: - 1. Size-Class Driven Shell Navigation & Sidebar Parity

    @Test("Unfolded Duo regular-width receives sectionShell and sidebar parity with same-width iPad")
    func unfoldedDuoAndIPadShareIdenticalChromePolicy() {
        #expect(HCShellChromePolicy.navigation(isRegularWidth: true) == .sectionShell)
        #expect(HCShellChromePolicy.usesSectionShell(isRegularWidth: true))
        #expect(HCShellChromePolicy.isSidebarColumn(inCompactStack: false))
        #expect(HCShellChromePolicy.hasDetailColumn(inCompactStack: false))

        // Narrow iPad Slide Over / folded Duo falls back to TabView + compact stack cards.
        #expect(HCShellChromePolicy.navigation(isRegularWidth: false) == .tabView)
        #expect(!HCShellChromePolicy.usesSectionShell(isRegularWidth: false))
        #expect(!HCShellChromePolicy.isSidebarColumn(inCompactStack: true))
        #expect(!HCShellChromePolicy.hasDetailColumn(inCompactStack: true))

        // Container width drives sidebar column sizing rather than device idiom.
        let narrowRegular = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: false, containerWidth: 720)
        let wideRegular = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: false, containerWidth: 834)
        let invalidWidth = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: false, containerWidth: 0)
        let nanWidth = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: false, containerWidth: .nan)
        #expect(narrowRegular == .init(min: 240, ideal: 280, max: 360))
        #expect(wideRegular == .init(min: 260, ideal: 320, max: 400))
        #expect(invalidWidth == wideRegular)
        #expect(nanWidth == wideRegular)
    }

    // MARK: - 2. iPad Stage Manager Tall Regular Window Posture & Hysteresis

    @Test("iPad Stage Manager tall regular window classifies as tallRegular with hysteresis")
    func stageManagerTallRegularWindowPosture() {
        let tallWindow = CGSize(width: 700, height: 1024)
        let posture = HCDuoAdaptiveLayoutPolicy.quantizedPosture(size: tallWindow, isRegularWidth: true)
        #expect(posture == .tallRegular)
        #expect(HCDuoAdaptiveLayoutPolicy.preferredSplitColumnVisibility(posture: posture, hasActiveSession: true) == .detailOnly)
        #expect(HCDuoAdaptiveLayoutPolicy.preferredSplitColumnVisibility(posture: posture, hasActiveSession: false) == .all)

        // Crossing into near-square band (<16pt difference) holds previous regular posture.
        let nearSquareSlightlyWide = CGSize(width: 810, height: 800)
        #expect(
            HCDuoAdaptiveLayoutPolicy.quantizedPosture(
                size: nearSquareSlightlyWide,
                isRegularWidth: true,
                previous: .tallRegular
            ) == .tallRegular
        )
        // Once width exceeds height by >= 16pt, transitions cleanly to wideRegular.
        let wideWindow = CGSize(width: 816, height: 800)
        #expect(
            HCDuoAdaptiveLayoutPolicy.quantizedPosture(
                size: wideWindow,
                isRegularWidth: true,
                previous: .tallRegular
            ) == .wideRegular
        )
        // Compact width always overrides previous regular history.
        #expect(
            HCDuoAdaptiveLayoutPolicy.quantizedPosture(
                size: CGSize(width: 375, height: 812),
                isRegularWidth: false,
                previous: .wideRegular
            ) == .compact
        )
    }

    // MARK: - 3. Compact-Height Autocomplete Max Height

    @Test("ComposerAutocompletePolicy scales height by compact vertical/horizontal size class, not idiom")
    func autocompleteMaxHeightRespondsToCompactHeightAndKeyboard() {
        // Compact height/width + active keyboard trims height to avoid crowding above the keyboard.
        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: true, isCompactHeight: true) == 168)
        // Compact height/width without software keyboard keeps full room.
        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: false, isCompactHeight: true) == 220)
        // Regular height & width (unfolded Duo, iPad split/full, macOS) keeps generous room even with keyboard.
        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: true, isCompactHeight: false) == 220)
        #expect(ComposerAutocompletePolicy.maxHeight(isKeyboardActive: false, isCompactHeight: false) == 220)
    }

    // MARK: - 4. Keyboard Frame Coordinate Conversion & Window Isolation

    @Test("HCKeyboardFramePolicy handles docked, floating, and off-window keyboard frames cleanly")
    func keyboardFrameGeometryCoversOnlyDockedComposerOverlap() {
        let duoWindow = CGRect(x: 0, y: 0, width: 720, height: 810)
        // Full-width software keyboard docked at bottom of unfolded Duo window.
        #expect(HCKeyboardFramePolicy.coversComposer(
            endFrame: CGRect(x: 0, y: 520, width: 720, height: 290),
            windowBounds: duoWindow
        ))
        // Hardware keyboard shortcut bar only (~55pt tall).
        #expect(!HCKeyboardFramePolicy.coversComposer(
            endFrame: CGRect(x: 0, y: 755, width: 720, height: 55),
            windowBounds: duoWindow
        ))
        // Floating undocked keyboard (narrower than 85% of window).
        #expect(!HCKeyboardFramePolicy.coversComposer(
            endFrame: CGRect(x: 200, y: 450, width: 320, height: 260),
            windowBounds: duoWindow
        ))
        // Dismissed keyboard off the bottom edge of the window.
        #expect(!HCKeyboardFramePolicy.coversComposer(
            endFrame: CGRect(x: 0, y: 810, width: 720, height: 290),
            windowBounds: duoWindow
        ))
    }

    #if canImport(UIKit)
    @MainActor
    @Test("HCKeyboardFramePolicy.coversComposer(_:in:) evaluates against caller window anchor")
    func keyboardFrameNotificationUsesProvidedWindow() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 720, height: 810))
        let dockedNote = Notification(
            name: UIResponder.keyboardWillShowNotification,
            object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 520, width: 720, height: 290)]
        )
        let floatingNote = Notification(
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 180, y: 460, width: 320, height: 260)]
        )
        let missingFrameNote = Notification(name: UIResponder.keyboardWillShowNotification, object: nil, userInfo: nil)

        #expect(HCKeyboardFramePolicy.coversComposer(dockedNote, in: window))
        #expect(!HCKeyboardFramePolicy.coversComposer(floatingNote, in: window))
        #expect(!HCKeyboardFramePolicy.coversComposer(missingFrameNote, in: window))
    }

    @MainActor
    @Test("HCClipboard listens to UIScene.didActivateNotification for multi-window refresh")
    func clipboardTriggersIncludeSceneActivation() {
        #expect(HCClipboard.imageAvailabilityTriggers.contains(UIPasteboard.changedNotification))
        #expect(HCClipboard.imageAvailabilityTriggers.contains(UIScene.didActivateNotification))
        #expect(HCClipboard.imageAvailabilityTriggers.contains(UIApplication.didBecomeActiveNotification))
    }
    #endif

    // MARK: - 5. @Entry Environment & FocusedValue Defaults

    @MainActor
    @Test("@Entry migrated environment and focused value keys preserve exact defaults and key paths")
    func entryMigratedEnvironmentAndFocusedDefaults() {
        let env = EnvironmentValues()
        #expect(env.hcToolbarVerticalEdge == nil)
        #expect(env.hcScenePhase == .active)
        #expect(env.hcPalette == HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false))

        let sceneKeyPath: WritableKeyPath<FocusedValues, SceneSession?> = \.happyClawSceneSession
        let storeKeyPath: WritableKeyPath<FocusedValues, AppStore?> = \.happyClawWindowStore
        #expect((sceneKeyPath as AnyKeyPath) != (storeKeyPath as AnyKeyPath))
    }
}
