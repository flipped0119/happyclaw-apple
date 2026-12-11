import SwiftUI
import HappyClawCore

// Composer shape and motion. Interaction design adapted from nwverse/persona (MIT License,
// Copyright (c) 2026 nwverse): its shell composer rests on one line and opens into a card,
// and its timings follow Telegram's input panel (numbers only). No code was copied.

/// The composer's shape on a phone-sized platform.
/// - `capsule`: at rest. One row — `+`, the field, the mic and the round action button.
/// - `card`: typing or holding something to send. The field over a toolbar row.
public enum HCComposerPresentation: Equatable, Sendable {
    case capsule
    case card

    public static func resolve(
        isDesktop: Bool,
        focused: Bool,
        hasDraft: Bool,
        hasAttachments: Bool,
        hasQueuedItems: Bool
    ) -> HCComposerPresentation {
        if isDesktop || focused || hasDraft || hasAttachments || hasQueuedItems { return .card }
        return .capsule
    }
}

public enum HCComposerMotion {
    /// The card opening with the keyboard: iOS 26's keyboard spring (critically damped).
    public static let keyboard = Animation.interpolatingSpring(mass: 1, stiffness: 555.027, damping: 47.118)
    /// Send growing into the round button's place, and what it replaces leaving.
    public static let swap = Animation.timingCurve(0.38, 0.7, 0.125, 1, duration: 0.4)
    public static let swapFade = Animation.easeInOut(duration: 0.2)
    /// Where the incoming button grows from: small, not zero, so scale has a size to start at.
    public static let swapFrom: CGFloat = 0.001
    /// The outgoing button shrinks to this as it fades.
    public static let swapTo: CGFloat = 0.2
    public static let swapBlur: CGFloat = 4
    /// The round button pressed: shrinks slowly, comes back quicker.
    public static let pressScale: CGFloat = 0.75
    public static let press = Animation.easeOut(duration: 0.4)
    public static let release = Animation.timingCurve(0.38, 0.7, 0.125, 1, duration: 0.25)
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
    static func hcComposerSwap(reduceMotion: Bool) -> AnyTransition {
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
struct HCComposerPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? HCComposerMotion.pressScale : 1)
            .animation(configuration.isPressed ? HCComposerMotion.press : HCComposerMotion.release, value: configuration.isPressed)
    }
}

enum HCComposerPlaceholder {
    static func text(streaming: Bool, steer: Bool) -> String {
        guard streaming else { return "发消息，/ 命令，@ 文件" }
        return steer ? "插队引导当前回复…" : "追问（排队发送）"
    }
}
