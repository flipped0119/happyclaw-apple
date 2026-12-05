import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

struct ServerLoginView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    @State private var serverURL: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var twoFactorCode: String = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                // Hero Brand Header
                VStack(spacing: 12) {
                    HCBrandMark(size: 62)
                    Text("HappyClaw")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.textPrimary)
                    Text("全功能原生 iOS 客户端 · Liquid Glass")
                        .font(.subheadline)
                        .foregroundStyle(palette.textMuted)
                }
                .padding(.top, 36)

                // Palette Quick Switcher on Login
                HStack(spacing: 8) {
                    ForEach(HappyClawColorScheme.allCases) { scheme in
                        let selected = store.appearance.colorScheme == scheme
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                store.appearance.colorScheme = scheme
                            }
                        } label: {
                            Text(scheme.displayName)
                                .font(.caption.weight(selected ? .semibold : .medium))
                                .foregroundStyle(selected ? palette.accent : palette.textSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    Capsule().fill(selected ? palette.accentSoft : palette.surface)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Form Card
                VStack(alignment: .leading, spacing: 14) {
                    if store.mfaChallenge == nil {
                        if !store.savedServerBookmarks.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("已同步的服务器（iCloud）", systemImage: "icloud")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textSecondary)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(store.savedServerBookmarks) { bookmark in
                                            Button {
                                                serverURL = bookmark.serverURL
                                                username = bookmark.username
                                            } label: {
                                                HStack(spacing: 5) {
                                                    Image(systemName: "server.rack")
                                                        .font(.caption2)
                                                    Text("\(bookmark.displayHost) · \(bookmark.username)")
                                                        .font(.caption.weight(.medium))
                                                }
                                                .foregroundStyle(palette.accent)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(Capsule().fill(palette.accentSoft))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                        fieldGroup(title: "服务器地址", placeholder: "https://happyclaw.example.com", text: $serverURL, isSecure: false)
                        fieldGroup(title: "用户名", placeholder: "输入 HappyClaw 账号", text: $username, isSecure: false)
                        fieldGroup(title: "密码", placeholder: "输入密码", text: $password, isSecure: true)
                    } else {
                        Text("两步验证（2FA）")
                            .font(.headline)
                            .foregroundStyle(palette.textPrimary)
                        Text("请输入身份验证器中的 6 位动态验证码。")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                        fieldGroup(title: "动态验证码", placeholder: "6 位数字", text: $twoFactorCode, isSecure: false)
                    }

                    if let error = store.authError {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(palette.danger)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(palette.danger)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.danger.opacity(0.10)))
                    }

                    Button {
                        Task {
                            if store.mfaChallenge == nil {
                                await store.signIn(serverURL: serverURL, username: username, password: password)
                            } else {
                                await store.submitTwoFactor(code: twoFactorCode)
                            }
                        }
                    } label: {
                        Text(store.mfaChallenge == nil ? "连接并登录" : "验证并登录")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(palette.onAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.accent))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.mfaChallenge == nil ? (serverURL.isEmpty || username.isEmpty || password.isEmpty) : twoFactorCode.isEmpty)
                    .opacity((store.mfaChallenge == nil ? (serverURL.isEmpty || username.isEmpty || password.isEmpty) : twoFactorCode.isEmpty) ? 0.55 : 1)
                    .padding(.top, 4)

                    if store.mfaChallenge != nil {
                        Button("返回账号登录") {
                            store.mfaChallenge = nil
                            twoFactorCode = ""
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textMuted)
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(20)
                .hcConcentricPaperCard(radius: .large)

                // Full-Platform Demo CTA
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        store.enterDemoMode()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles")
                        Text("进入全功能交互式 Demo 体验")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(palette.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .hcLiquidGlass(in: Capsule(), interactive: true, tinted: true)
                }
                .buttonStyle(.plain)

                Text("支持对话流式输出 · 工作区 · 智能体 · 自动化 · 记忆 · 能力中心 · 监控")
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 40)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            if serverURL.isEmpty && !store.serverURLString.isEmpty {
                serverURL = store.serverURLString
            }
        }
    }

    @ViewBuilder
    private func fieldGroup(title: String, placeholder: String, text: Binding<String>, isSecure: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
            Group {
                if isSecure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                }
            }
            .font(.body)
            .foregroundStyle(palette.textPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.border, lineWidth: 0.75)
                    )
            )
        }
    }
}
