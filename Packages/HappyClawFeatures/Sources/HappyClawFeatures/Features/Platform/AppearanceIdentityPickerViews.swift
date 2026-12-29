import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
#if canImport(UIKit)
import UIKit
#endif

struct AssistantIconPicker: View {
    @Environment(\.hcPalette) private var palette
    @Binding var selection: HCAssistantIconStyle
    @ScaledMetric(relativeTo: .caption) private var minimumWidth: CGFloat = 88
    @State private var isUpdatingHomeScreenIcon = false
    #if canImport(UIKit)
    @State private var homeScreenIconError: String?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                #if canImport(UIKit)
                Text("应用与助手图标")
                    .font(.subheadline.weight(.medium))
                #else
                Text("助手图标")
                    .font(.subheadline.weight(.medium))
                #endif
                Spacer()
                Text(selection.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimumWidth), spacing: 8)], spacing: 8) {
                ForEach(HCAssistantIconStyle.allCases) { style in
                    let selected = selection == style
                    let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                    Button {
                        let needsSync = needsHomeScreenIconSync(for: style)
                        guard !selected || needsSync else { return }
                        HCHaptics.selection()
                        if !selected {
                            selection = style
                        }
                        applyHomeScreenIconIfSupported(for: style)
                    } label: {
                        VStack(spacing: 6) {
                            HCBrandMark(size: 44, styleOverride: style)
                            Text(style.displayName)
                                .font(.caption)
                                .foregroundStyle(palette.textPrimary)
                                .multilineTextAlignment(.center)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .padding(.vertical, 10)
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(selected ? palette.accent.opacity(0.08) : Color.clear, in: shape)
                        .overlay {
                            shape.strokeBorder(
                                selected ? palette.accent.opacity(0.55) : palette.border.opacity(0.6),
                                lineWidth: selected ? 1.0 : 0.5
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
                    .disabled(isUpdatingHomeScreenIcon)
                    .accessibilityLabel("助手图标：\(style.displayName)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            #if canImport(UIKit)
            Text("选择「官方经典 / 曜石暗夜 / 暖陶土 / 星环双轨」将同步更新主屏幕应用图标")
                .hcFont(.caption)
                .foregroundStyle(palette.textMuted)
            if let homeScreenIconError {
                Text(homeScreenIconError)
                    .hcFont(.caption)
                    .foregroundStyle(palette.warning)
            }
            #endif
        }
        .padding(.vertical, 4)
    }

    private func needsHomeScreenIconSync(for style: HCAssistantIconStyle) -> Bool {
        #if canImport(UIKit)
        guard style.syncsHomeScreenAppIcon, UIApplication.shared.supportsAlternateIcons else { return false }
        return UIApplication.shared.alternateIconName != style.alternateAppIconName
        #else
        return false
        #endif
    }

    private func applyHomeScreenIconIfSupported(for style: HCAssistantIconStyle) {
        #if canImport(UIKit)
        guard style.syncsHomeScreenAppIcon else {
            homeScreenIconError = nil
            return
        }
        guard UIApplication.shared.supportsAlternateIcons else { return }
        let targetName = style.alternateAppIconName
        guard UIApplication.shared.alternateIconName != targetName else {
            homeScreenIconError = nil
            return
        }
        isUpdatingHomeScreenIcon = true
        homeScreenIconError = nil
        Task { @MainActor in
            defer { isUpdatingHomeScreenIcon = false }
            do {
                try await UIApplication.shared.setAlternateIconName(targetName)
            } catch {
                homeScreenIconError = "主屏幕图标未能切换，可再次点击重试"
            }
        }
        #endif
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
