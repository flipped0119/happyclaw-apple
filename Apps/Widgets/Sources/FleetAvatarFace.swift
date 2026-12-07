import SwiftUI
import HappyClawCore

/// Visual mood for the circular HappyClaw Dynamic Island & Lock Screen avatar.
/// Static by design (no repeating animations inside ActivityKit / WidgetKit views).
enum HCFleetAvatarMood: Equatable {
    case needsYou
    case working
    case failed
    case done
    case idle
    case stale

    static func resolve(phase: HCFleetPhase, isStale: Bool) -> HCFleetAvatarMood {
        if isStale { return .stale }
        switch phase {
        case .needsYou: return .needsYou
        case .working: return .working
        case .failed: return .failed
        case .done: return .done
        case .none: return .idle
        }
    }

    var ringColor: Color {
        switch self {
        case .needsYou: return HCFleetPalette.needsYou.dot(onDark: true)
        case .working: return HCFleetPalette.working.dot(onDark: true).opacity(0.85)
        case .failed: return HCFleetPalette.failed.dot(onDark: true)
        case .done: return HCFleetPalette.done.dot(onDark: true).opacity(0.85)
        case .idle: return Color.white.opacity(0.24)
        case .stale: return Color.white.opacity(0.28)
        }
    }

    var ringWidth: CGFloat {
        switch self {
        case .needsYou, .failed: return 1.6
        case .working, .done: return 1.25
        case .idle, .stale: return 1.0
        }
    }
}

/// Pure-vector circular HappyClaw avatar rendered cleanly at 22pt–26pt inside the Dynamic Island
/// and Lock Screen card, honoring the user's chosen `HCAssistantIconStyle` and accent palette.
struct HCFleetAvatarFace: View {
    let look: HCFleetAvatarLook
    let mood: HCFleetAvatarMood
    let size: CGFloat

    private var accent: Color {
        mood == .stale ? Color.white.opacity(0.58) : HCFleetPalette.brandAccent(for: look)
    }

    private var secondary: Color {
        mood == .stale ? Color.white.opacity(0.35) : HCFleetPalette.brandSecondary(for: look)
    }

    var body: some View {
        ZStack {
            // Deep obsidian circular medallion with subtle radial warm glow so it sits naturally on pure OLED black.
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            accent.opacity(mood == .stale ? 0.14 : 0.34),
                            Color(hcHex: 0x16181F),
                            Color(hcHex: 0x0C0D11)
                        ],
                        center: .center,
                        startRadius: 0,
                        endRadius: size * 0.56
                    )
                )

            avatarArtwork
                .saturation(mood == .stale ? 0 : 1)
                .opacity(mood == .stale ? 0.62 : 1)

            // Subtle inner specular highlight + phase status rim.
            Circle()
                .strokeBorder(mood.ringColor, lineWidth: mood.ringWidth)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var avatarArtwork: some View {
        switch look.iconStyle {
        case .classic:
            classicLobsterMark
        case .baby:
            babyMascotMark
        case .hermes:
            hermesWingMark
        case .persona:
            personaFaceMark
        case .terminal:
            terminalBadgeMark
        case .paw:
            pawBadgeMark
        }
    }

    /// Classic HappyClaw mascot: warm coral-amber rounded lobster head with twin curved antennae & expressive eyes.
    private var classicLobsterMark: some View {
        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let gradient = Gradient(colors: [secondary, accent])

            // Twin friendly pincer antennae curving inward at top
            var leftAnt = Path()
            leftAnt.move(to: CGPoint(x: w * 0.36, y: h * 0.32))
            leftAnt.addQuadCurve(
                to: CGPoint(x: w * 0.24, y: h * 0.19),
                control: CGPoint(x: w * 0.23, y: h * 0.29)
            )
            var rightAnt = Path()
            rightAnt.move(to: CGPoint(x: w * 0.64, y: h * 0.32))
            rightAnt.addQuadCurve(
                to: CGPoint(x: w * 0.76, y: h * 0.19),
                control: CGPoint(x: w * 0.77, y: h * 0.29)
            )
            let antStyle = StrokeStyle(lineWidth: max(1.4, w * 0.085), lineCap: .round)
            context.stroke(leftAnt, with: .color(secondary), style: antStyle)
            context.stroke(rightAnt, with: .color(secondary), style: antStyle)

            // Rounded cute carapace head
            let headRect = CGRect(x: w * 0.21, y: h * 0.28, width: w * 0.58, height: h * 0.50)
            let headPath = Path(roundedRect: headRect, cornerRadius: w * 0.26)
            context.fill(
                headPath,
                with: .linearGradient(
                    gradient,
                    startPoint: CGPoint(x: w * 0.5, y: h * 0.25),
                    endPoint: CGPoint(x: w * 0.5, y: h * 0.80)
                )
            )

            // Expressive eyes that subtly reflect mood
            drawEyes(in: &context, width: w, height: h, eyeY: h * 0.51, eyeSpread: w * 0.125, eyeRadius: max(1.35, w * 0.068))
        }
    }

    /// Baby HappyClaw mascot: soft chubby cream-coral round face with warm blush cheeks.
    private var babyMascotMark: some View {
        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height

            let faceRect = CGRect(x: w * 0.18, y: h * 0.21, width: w * 0.64, height: h * 0.60)
            let facePath = Path(ellipseIn: faceRect)
            context.fill(
                facePath,
                with: .linearGradient(
                    Gradient(colors: [Color(hcHex: 0xFFE6D5), secondary]),
                    startPoint: CGPoint(x: w * 0.5, y: h * 0.18),
                    endPoint: CGPoint(x: w * 0.5, y: h * 0.84)
                )
            )

            // Warm rosy cheeks
            let cheekR = w * 0.065
            context.fill(
                Path(ellipseIn: CGRect(x: w * 0.27 - cheekR, y: h * 0.57 - cheekR * 0.7, width: cheekR * 2, height: cheekR * 1.4)),
                with: .color(accent.opacity(0.45))
            )
            context.fill(
                Path(ellipseIn: CGRect(x: w * 0.73 - cheekR, y: h * 0.57 - cheekR * 0.7, width: cheekR * 2, height: cheekR * 1.4)),
                with: .color(accent.opacity(0.45))
            )

            drawEyes(in: &context, width: w, height: h, eyeY: h * 0.47, eyeSpread: w * 0.12, eyeRadius: max(1.3, w * 0.065))
        }
    }

    /// Hermes wing badge: crisp angled geometric wing/bolt glyph.
    private var hermesWingMark: some View {
        Image(systemName: "bolt.fill")
            .font(.system(size: size * 0.50, weight: .bold))
            .foregroundStyle(
                LinearGradient(colors: [secondary, accent], startPoint: .topLeading, endPoint: .bottomTrailing)
            )
    }

    /// Persona-inspired circular face: clean dark-on-light minimal avatar with expressive eyes & subtle mouth.
    private var personaFaceMark: some View {
        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height

            let faceRect = CGRect(x: w * 0.18, y: h * 0.18, width: w * 0.64, height: h * 0.64)
            context.fill(
                Path(ellipseIn: faceRect),
                with: .linearGradient(
                    Gradient(colors: [Color.white.opacity(0.95), Color(hcHex: 0xE2E6EE)]),
                    startPoint: CGPoint(x: w * 0.5, y: h * 0.15),
                    endPoint: CGPoint(x: w * 0.5, y: h * 0.85)
                )
            )

            // Accent hair swoop along top rim
            var cap = Path()
            cap.addArc(
                center: CGPoint(x: w * 0.5, y: h * 0.48),
                radius: w * 0.32,
                startAngle: .degrees(200),
                endAngle: .degrees(340),
                clockwise: false
            )
            context.stroke(cap, with: .color(accent), style: StrokeStyle(lineWidth: max(1.8, w * 0.11), lineCap: .round))

            drawEyes(in: &context, width: w, height: h, eyeY: h * 0.49, eyeSpread: w * 0.115, eyeRadius: max(1.25, w * 0.062))
        }
    }

    /// Terminal prompt badge: crisp `>_` symbol in brand accent.
    private var terminalBadgeMark: some View {
        Image(systemName: "apple.terminal.fill")
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(
                LinearGradient(colors: [secondary, accent], startPoint: .topLeading, endPoint: .bottomTrailing)
            )
    }

    /// Paw print badge: crisp vector paw emblem.
    private var pawBadgeMark: some View {
        Image(systemName: "pawprint.fill")
            .font(.system(size: size * 0.48, weight: .bold))
            .foregroundStyle(
                LinearGradient(colors: [secondary, accent], startPoint: .top, endPoint: .bottom)
            )
    }

    private func drawEyes(
        in context: inout GraphicsContext,
        width w: CGFloat,
        height h: CGFloat,
        eyeY: CGFloat,
        eyeSpread: CGFloat,
        eyeRadius: CGFloat
    ) {
        let darkEye = Color(hcHex: 0x101218)
        let leftCenter = CGPoint(x: w * 0.5 - eyeSpread, y: eyeY)
        let rightCenter = CGPoint(x: w * 0.5 + eyeSpread, y: eyeY)

        if mood == .stale {
            // Sleeping closed eyes when offline / stale
            let stroke = StrokeStyle(lineWidth: max(1.1, w * 0.055), lineCap: .round)
            for center in [leftCenter, rightCenter] {
                var dash = Path()
                dash.move(to: CGPoint(x: center.x - eyeRadius, y: center.y))
                dash.addLine(to: CGPoint(x: center.x + eyeRadius, y: center.y))
                context.stroke(dash, with: .color(darkEye), style: stroke)
            }
            return
        }

        for center in [leftCenter, rightCenter] {
            let rect = CGRect(
                x: center.x - eyeRadius,
                y: center.y - eyeRadius,
                width: eyeRadius * 2,
                height: eyeRadius * 2
            )
            context.fill(Path(ellipseIn: rect), with: .color(darkEye))
            // Tiny catchlight dot so the face feels alive even at 22pt
            let glintR = eyeRadius * 0.36
            let glintRect = CGRect(
                x: center.x - eyeRadius * 0.45,
                y: center.y - eyeRadius * 0.52,
                width: glintR * 2,
                height: glintR * 2
            )
            context.fill(Path(ellipseIn: glintRect), with: .color(.white.opacity(0.9)))
        }

        // Subtle mouth cue for happy/done or attentive states
        let mouthStroke = StrokeStyle(lineWidth: max(1.0, w * 0.048), lineCap: .round)
        var mouth = Path()
        switch mood {
        case .done, .idle:
            mouth.move(to: CGPoint(x: w * 0.44, y: eyeY + eyeRadius * 1.9))
            mouth.addQuadCurve(
                to: CGPoint(x: w * 0.56, y: eyeY + eyeRadius * 1.9),
                control: CGPoint(x: w * 0.50, y: eyeY + eyeRadius * 2.8)
            )
            context.stroke(mouth, with: .color(darkEye.opacity(0.85)), style: mouthStroke)
        case .needsYou:
            let oR = eyeRadius * 0.72
            let oRect = CGRect(x: w * 0.5 - oR, y: eyeY + eyeRadius * 1.5, width: oR * 2, height: oR * 2)
            context.fill(Path(ellipseIn: oRect), with: .color(darkEye.opacity(0.88)))
        case .failed:
            mouth.move(to: CGPoint(x: w * 0.44, y: eyeY + eyeRadius * 2.5))
            mouth.addQuadCurve(
                to: CGPoint(x: w * 0.56, y: eyeY + eyeRadius * 2.5),
                control: CGPoint(x: w * 0.50, y: eyeY + eyeRadius * 1.7)
            )
            context.stroke(mouth, with: .color(darkEye.opacity(0.85)), style: mouthStroke)
        case .working, .stale:
            break
        }
    }
}
