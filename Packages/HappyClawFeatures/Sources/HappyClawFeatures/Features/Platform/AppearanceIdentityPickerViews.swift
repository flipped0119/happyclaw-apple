import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

struct AssistantIconPicker: View {
    @Environment(\.hcPalette) private var palette
    @Binding var selection: HCAssistantIconStyle
    @ScaledMetric(relativeTo: .caption) private var minimumWidth: CGFloat = 84

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("助手图标样式")
                .font(.subheadline.weight(.medium))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimumWidth), spacing: 8)], spacing: 8) {
                ForEach(HCAssistantIconStyle.allCases) { style in
                    let selected = selection == style
                    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                    Button {
                        guard !selected else { return }
                        HCHaptics.selection()
                        selection = style
                    } label: {
                        VStack(spacing: 6) {
                            HCBrandMark(size: 32, styleOverride: style)
                            Text(style.displayName)
                                .font(.caption)
                                .foregroundStyle(palette.textPrimary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2, reservesSpace: true)
                        }
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(selected ? palette.accent.opacity(0.07) : Color.clear, in: shape)
                        .overlay {
                            shape.strokeBorder(
                                selected ? palette.accent.opacity(0.55) : palette.border.opacity(0.6),
                                lineWidth: 0.5
                            )
                        }
                        .overlay(alignment: .topTrailing) {
                            if selected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(palette.accent)
                                    .padding(5)
                            }
                        }
                        .contentShape(shape)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("助手图标：\(style.displayName)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct BrandAccentPicker: View {
    @Environment(\.hcPalette) private var palette
    @Binding var selection: HCBrandAccentPreset

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("徽标光晕点缀色")
                .font(.subheadline.weight(.medium))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 4)], spacing: 4) {
                ForEach(HCBrandAccentPreset.allCases) { preset in
                    let selected = selection == preset
                    let token = preset.hex.map { RGBColorToken(hex: $0) } ?? palette.tokens.accent
                    let color = Color(token: token)
                    Button {
                        guard !selected else { return }
                        HCHaptics.selection()
                        selection = preset
                    } label: {
                        Circle()
                            .fill(color)
                            .frame(width: 28, height: 28)
                            .overlay(Circle().strokeBorder(palette.border.opacity(0.6), lineWidth: 0.5))
                            .overlay {
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(token.relativeLuminance > 0.18 ? Color.black : Color.white)
                                }
                            }
                            .padding(4)
                            .background(color.opacity(selected ? 0.16 : 0), in: Circle())
                            .overlay(Circle().strokeBorder(color.opacity(selected ? 0.45 : 0), lineWidth: 0.5))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("徽标光晕点缀色：\(preset.displayName)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .padding(.top, 4)
    }
}
