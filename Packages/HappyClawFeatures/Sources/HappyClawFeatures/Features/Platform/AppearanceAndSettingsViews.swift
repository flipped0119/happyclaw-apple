import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

struct AppearanceSettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    var body: some View {
        @Bindable var bindableStore = store

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Live Reading Preview Card
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        HCBrandMark(size: 24)
                        Text("HappyClaw 视觉预览")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        HCStatusBadge(store.appearance.colorScheme.displayName, tone: .accent)
                    }
                    Text("遵循 iOS 26 / iOS 27.1 原生 Liquid Glass 与 iPhone Duo 自适应容器规范：原生 TabView、NavigationSplitView 与 Inspector 随折叠/展开平滑切换，对话正文保持温润纸感阅读体验。")
                        .font(palette.proseFont(size: 15.5))
                        .foregroundStyle(palette.textPrimary)
                        .lineSpacing(4)
                }
                .padding(16)
                .hcPaperCard(cornerRadius: 20)

                // Color Scheme Cards (Synced with HappyClaw Web globals.css)
                VStack(alignment: .leading, spacing: 10) {
                    HCSectionHeader("官方主题色板", trailing: "同步 HappyClaw Web")
                    VStack(spacing: 10) {
                        ForEach(HappyClawColorScheme.allCases) { scheme in
                            let selected = store.appearance.colorScheme == scheme
                            let previewTokens = HappyClawColorTokens.resolve(scheme: scheme, isDark: palette.isDark)
                            Button {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    store.appearance.colorScheme = scheme
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    HStack(spacing: -6) {
                                        Circle()
                                            .fill(Color(token: previewTokens.canvas))
                                            .frame(width: 24, height: 24)
                                            .overlay(Circle().strokeBorder(Color(token: previewTokens.border), lineWidth: 1))
                                        Circle()
                                            .fill(Color(token: previewTokens.accent))
                                            .frame(width: 24, height: 24)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(scheme.displayName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(palette.textPrimary)
                                        Text(scheme.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(palette.textMuted)
                                    }
                                    Spacer()
                                    if selected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(palette.accent)
                                    }
                                }
                                .padding(14)
                                .hcPaperCard(cornerRadius: 16)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Light / Dark Mode
                VStack(alignment: .leading, spacing: 10) {
                    HCSectionHeader("明暗外观")
                    Picker("明暗外观", selection: $bindableStore.appearance.appearanceMode) {
                        ForEach(HappyClawAppearanceMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                // Anthropic Serif Toggle
                VStack(alignment: .leading, spacing: 10) {
                    HCSectionHeader("排版风格")
                    Toggle(isOn: $bindableStore.appearance.useAnthropicSerif) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Claude 衬线阅读字体")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text("为 AI 回复长文本启用衬线体排版，提升沉浸式阅读质感")
                                .font(.caption)
                                .foregroundStyle(palette.textMuted)
                        }
                    }
                    .tint(palette.accent)
                    .padding(14)
                    .hcPaperCard()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity)
        }
        .background(palette.canvas.ignoresSafeArea())
        .navigationTitle("外观与液态玻璃")
    }
}

struct AccountSettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    var body: some View {
        @Bindable var bindableStore = store

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 12) {
                    infoRow("当前账号", store.currentUser?.displayName ?? store.currentUser?.username ?? "未登录")
                    Divider()
                    infoRow("角色权限", store.currentUser?.role ?? "member")
                    Divider()
                    infoRow("服务端地址", store.serverURLString)
                    Divider()
                    infoRow("模式", store.isDemoMode ? "Demo 体验模式" : "真实服务器连接")
                }
                .padding(14)
                .hcPaperCard()

                VStack(alignment: .leading, spacing: 12) {
                    HCSectionHeader("iCloud 跨设备同步", trailing: "仅同步客户端状态")
                    VStack(spacing: 12) {
                        Toggle(isOn: $bindableStore.iCloudSyncEnabled) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("同步主题、服务器列表与草稿")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                Text("经 Apple iCloud KVS 同步外观、常用服务器与未发出草稿")
                                    .font(.caption)
                                    .foregroundStyle(palette.textMuted)
                            }
                        }
                        .tint(palette.accent)

                        Divider()

                        Toggle(isOn: $bindableStore.iCloudKeychainEnabled) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("iCloud 钥匙串跨设备免登")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                Text("端到端加密同步登录凭据；任一设备主动退出将撤销共享会话")
                                    .font(.caption)
                                    .foregroundStyle(palette.textMuted)
                            }
                        }
                        .tint(palette.accent)

                        Divider()

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("已同步服务器书签：\(store.savedServerBookmarks.count)")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(palette.textSecondary)
                                if let syncedAt = store.lastCloudSyncAt {
                                    Text("上次同步：\(syncedAt.formatted(date: .omitted, time: .shortened))")
                                        .font(.caption2)
                                        .foregroundStyle(palette.textMuted)
                                }
                            }
                            Spacer()
                            Button("立即同步") {
                                store.syncWithCloudNow(showFeedback: true)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                            .disabled(!store.iCloudSyncEnabled)
                        }

                        Text("隐私边界：聊天记录、记忆与工作区文件仅存于你的自托管 HappyClaw 服务端，绝不写入 iCloud。")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(14)
                    .hcPaperCard()
                }

                Button {
                    Task { await store.signOut() }
                } label: {
                    Text(store.isDemoMode ? "退出 Demo 并返回登录页" : "退出当前账号")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.danger)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .hcPaperCard()
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity)
        }
        .background(palette.canvas.ignoresSafeArea())
        .navigationTitle("账号与服务器设置")
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(palette.textSecondary)
            Spacer()
            Text(value)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
        }
    }
}

/// Interactive 1:1 Web-to-iOS Parity Registry so developers can audit and map new HappyClaw Web iterations.
struct WebParityRegistryView: View {
    @Environment(\.hcPalette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("每一项 HappyClaw Web 路由与 REST API 均通过 HappyClawCore/FeatureRegistry 显式注册至 iOS 客户端。后续官网新增页面时，只需按 3 步（Model+API → FeatureRegistry → FeatureView）即可无冲突并入。")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .padding(14)
                    .hcPaperCard()

                ForEach(FeatureCategory.allCases, id: \.self) { category in
                    let items = FeatureRegistry.features(in: category)
                    VStack(alignment: .leading, spacing: 8) {
                        HCSectionHeader(category.rawValue, trailing: "\(items.count)")
                        VStack(spacing: 10) {
                            ForEach(items) { item in
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Label(item.title, systemImage: item.systemImage)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(palette.textPrimary)
                                        Spacer()
                                        HCStatusBadge(item.webRoute, tone: .accent)
                                    }
                                    Text("Web: \(item.webPageFile)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(palette.textMuted)
                                    Text("API: \(item.apiPrefix)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(palette.textSecondary)
                                }
                                .padding(12)
                                .hcPaperCard(cornerRadius: 14)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity)
        }
        .background(palette.canvas.ignoresSafeArea())
        .navigationTitle("官网能力映射表")
    }
}
