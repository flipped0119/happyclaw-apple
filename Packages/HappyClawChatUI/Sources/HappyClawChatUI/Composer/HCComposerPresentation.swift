import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

// Composer shape and motion. Interaction design adapted from nwverse/persona (MIT License,
// Copyright (c) 2026 nwverse): its shell composer rests on one line and opens into a card,
// and its timings follow Telegram's input panel (numbers only). No code was copied.

/// The composer's resting vs editing shape across mobile form factors (iPhone, iPhone Duo folded
/// and unfolded, iPad) and desktop (macOS).
/// - `capsule`: at rest on all mobile form factors. One 48pt row (`+`, the field, and active
///   run/send controls). Queued follow-ups float as a detached 32pt strip above it instead of
///   inflating the empty composer into a two-tier card.
/// - `card`: typing, holding a draft/attachments/reply, editing a queued item, or resting on macOS.
public enum HCComposerPresentation: Equatable, Sendable {
    case capsule
    case card

    /// Only true macOS desktop keeps the two-tier `.card` composer open at rest (FLP-506).
    /// iPhone, iPhone Duo (outer & unfolded), and iPad all rest as a 48pt single-row `.capsule`.
    public static func keepsCardAtRest(isMac: Bool) -> Bool {
        isMac
    }

    public static func resolve(
        isDesktop: Bool,
        focused: Bool,
        hasDraft: Bool,
        hasAttachments: Bool,
        hasQueuedItems: Bool
    ) -> HCComposerPresentation {
        _ = hasQueuedItems
        if isDesktop || focused || hasDraft || hasAttachments { return .card }
        return .capsule
    }

    public static func resolve(
        isDesktop: Bool,
        focused: Bool,
        hasDraft: Bool,
        hasAttachments: Bool,
        hasQueuedItems: Bool,
        holdingCardAfterSend: Bool
    ) -> HCComposerPresentation {
        if holdingCardAfterSend { return .card }
        return resolve(
            isDesktop: isDesktop, focused: focused, hasDraft: hasDraft,
            hasAttachments: hasAttachments, hasQueuedItems: hasQueuedItems
        )
    }

    /// Determines whether the composer itself should be treated as focused for `.capsule` -> `.card`
    /// expansion. While the user is editing an inline queued follow-up item (and has not focused
    /// the composer field), keyboard visibility belongs to the queued editor rather than the composer.
    public static func isComposerFocusedForPresentation(
        isComposerFieldFocused: Bool,
        isKeyboardActive: Bool,
        isEditingQueuedItem: Bool
    ) -> Bool {
        if isComposerFieldFocused { return true }
        return isKeyboardActive && !isEditingQueuedItem
    }
}

/// Placement of the queued follow-ups strip relative to the composer container (FLP-506).
public enum HCComposerQueuedTrayPlacement: Equatable, Sendable {
    case hidden
    /// Detached compact glass strip floating above the mobile composer (`capsule` and `card`),
    /// preserving `QueuedFollowUpsPanel` structural identity, scroll position, and inline editor
    /// focus across `.capsule <-> .card` transitions.
    case detachedAboveComposer
    /// Fused inside the top edge of the always-card macOS desktop composer.
    case fusedInsideCard

    public static func resolve(
        keepsCardAtRest: Bool,
        hasQueuedItems: Bool
    ) -> HCComposerQueuedTrayPlacement {
        guard hasQueuedItems else { return .hidden }
        return keepsCardAtRest ? .fusedInsideCard : .detachedAboveComposer
    }
}

public enum HCComposerPostSendHoldPolicy {
    public static let holdDuration: Duration = .milliseconds(350)

    public static func shouldHoldCardOnSend(
        isDesktop: Bool, isKeyboardActive: Bool, isComposerFocused: Bool
    ) -> Bool {
        !isDesktop && (isKeyboardActive || isComposerFocused)
    }

    public static func shouldReleaseHold(
        isKeyboardActive: Bool, wasKeyboardActive: Bool, manualDismiss: Bool
    ) -> Bool {
        manualDismiss || (wasKeyboardActive && !isKeyboardActive)
    }

    public static func shouldRestoreFocusAfterSend(
        isDesktop: Bool, isKeyboardActive: Bool, wasComposerFocused: Bool
    ) -> Bool {
        !isDesktop && (isKeyboardActive || wasComposerFocused)
    }
}

public enum HCComposerMotion {
    /// The card opening with the keyboard: iOS 26's keyboard spring (critically damped).
    public static let keyboard = HCMotion.composerKeyboard
    /// Send growing into the round button's place, and what it replaces leaving.
    public static let swap = HCMotion.composerSwap
    /// Where the incoming button grows from: small, not zero, so scale has a size to start at.
    public static let swapFrom: CGFloat = 0.001
    /// The outgoing button shrinks to this as it fades.
    public static let swapTo: CGFloat = 0.2
    public static let swapBlur: CGFloat = 4
    /// The round button pressed: shrinks slowly, comes back quicker.
    public static let pressScale: CGFloat = 0.75
    public static let press = HCMotion.composerPress
    public static let release = HCMotion.composerRelease
}

private struct HCComposerSwapModifier: ViewModifier {
    var scale: CGFloat
    var opacity: Double
    var blur: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale, anchor: .trailing)
            .opacity(opacity)
            .blur(radius: blur)
    }
}

extension AnyTransition {
    /// Grows from a point by the trailing edge with a slight blur; leaves shrinking to 0.2 and fading.
    public static func hcComposerSwap(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .modifier(
                active: HCComposerSwapModifier(scale: HCComposerMotion.swapFrom, opacity: 0, blur: HCComposerMotion.swapBlur),
                identity: HCComposerSwapModifier(scale: 1, opacity: 1, blur: 0)
            ),
            removal: .modifier(
                active: HCComposerSwapModifier(scale: HCComposerMotion.swapTo, opacity: 0, blur: 0),
                identity: HCComposerSwapModifier(scale: 1, opacity: 1, blur: 0)
            )
        )
    }
}

/// The composer's round buttons (send, stop): a deep, slow press and a quick release.
public struct HCComposerPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? HCComposerMotion.pressScale : 1)
            .animation(HCMotion.resolve(configuration.isPressed ? HCComposerMotion.press : HCComposerMotion.release, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

public enum HCComposerPlaceholder {
    public static func text(streaming: Bool, steer: Bool) -> String {
        guard streaming else { return "发消息，/ 命令，@ 文件" }
        return steer ? "插队引导当前回复…" : "追问（排队发送）"
    }
}
