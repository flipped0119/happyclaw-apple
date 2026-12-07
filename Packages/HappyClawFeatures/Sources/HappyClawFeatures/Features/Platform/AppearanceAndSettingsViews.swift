import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

#if os(iOS)
import ActivityKit
import UIKit
#endif

/// Native macOS Settings window tabs (`⌘,`) hosting Appearance, Voice Input, and Account views.
public struct HappyClawSettingsTabsView: View {
    public init() {}

    public var body: some View {
        TabView {
            AppearanceSettingsView()
                .tabItem {
                    Label("外观主题", systemImage: "paintpalette")
                }
            VoiceInputSettingsView()
                .tabItem {
                    Label("语音与离线模型", systemImage: "waveform.and.mic")
                }
            AccountSettingsView(embeddedInSettingsWindow: true)
                .tabItem {
                    Label("账号与连接", systemImage: "gearshape")
                }
        }
    }
}

struct AppearanceSettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    var body: some View {
        @Bindable var bindableStore = store

        Form {
            // 1. Lightweight Telegram-style Live Theme Gallery (zero nested ScrollViews or textSelection
            //    inside UICollectionView Form cells so rapid theme switching is 60fps and crash-free on iOS 26/27).
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        HCBrandMark(size: 24)
                        Text("实时主题画廊")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        HCStatusBadge(palette.scheme.displayName, tone: .accent)
                    }

                    // Simulated User Bubble
                    HStack {
                        Spacer(minLength: 36)
                        Text("帮我对比一下当前主题的正文、代码与 Diff 高亮观感")
                            .font(.subheadline)
                            .foregroundStyle(palette.textPrimary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: palette.bubbleCornerRadius, style: .continuous)
                                    .fill(palette.userBubble)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: palette.bubbleCornerRadius, style: .continuous)
                                            .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.7)
                                    )
                            )
                    }

                    // Simulated Assistant Reply (Prose + Quote + Compact Diff/Code Preview)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("已切换至「\(palette.scheme.displayName)」风格，支持**日夜双主题**、全局字号与代码块换行调节。")
                            .font(palette.proseFont(size: 15))
                            .foregroundStyle(palette.textPrimary)
                            .lineSpacing(3.5)

                        HStack(alignment: .top, spacing: 8) {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(palette.accent.opacity(0.8))
                                .frame(width: 3, height: 18)
                            Text("引用块与 Diff 高亮实时跟随主题色板。")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: max(8, palette.cardCornerRadius - 4), style: .continuous)
                                .fill(palette.surface.opacity(0.7))
                        )

                        VStack(alignment: .leading, spacing: 3) {
                            Text("swift · diff")
                                .font(.caption2.weight(.semibold).monospaced())
                                .foregroundStyle(palette.textMuted)
                            Text("- let oldTabBarHidden = false")
                                .font(palette.codeFont)
                                .foregroundStyle(palette.danger)
                                .lineLimit(palette.wrapsCodeLines ? nil : 1)
                                .padding(.horizontal, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.danger.opacity(palette.isDark ? 0.16 : 0.11))
                            Text("+ let hideTabBarInChat = isCompact")
                                .font(palette.codeFont)
                                .foregroundStyle(palette.success)
                                .lineLimit(palette.wrapsCodeLines ? nil : 1)
                                .padding(.horizontal, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.success.opacity(palette.isDark ? 0.16 : 0.11))
                        }
                        .padding(9)
                        .background(
                            RoundedRectangle(cornerRadius: max(8, palette.cardCornerRadius - 2), style: .continuous)
                                .fill(palette.codeBackground)
                                .overlay(
                                    RoundedRectangle(cornerRadius: max(8, palette.cardCornerRadius - 2), style: .continuous)
                                        .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.7)
                                )
                        )
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: palette.cardCornerRadius, style: .continuous)
                            .fill(palette.canvas)
                            .overlay(
                                RoundedRectangle(cornerRadius: palette.cardCornerRadius, style: .continuous)
                                    .strokeBorder(palette.border.opacity(0.6), lineWidth: 0.6)
                            )
                    )
                }
                .padding(.vertical, 4)
                .listRowBackground(palette.surface)
            } header: {
                Text("所见即所得预览")
            }

            // 2. Light / Dark Mode + Independent Dual Theme Selection
            Section {
                Picker("明暗外观", selection: $bindableStore.appearance.appearanceMode) {
                    ForEach(HappyClawAppearanceMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: store.appearance.appearanceMode) { _, _ in
                    HCHaptics.selection()
                }
                .listRowBackground(palette.surface)

                Toggle(isOn: $bindableStore.appearance.separateLightDarkThemes) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("浅色与深色分别指定主题")
                        Text("例如白天用温润羊皮纸、夜间自动切午夜星蓝")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: store.appearance.separateLightDarkThemes) { _, enabled in
                    HCHaptics.selection()
                    if enabled && store.appearance.lightColorScheme == store.appearance.darkColorScheme {
                        store.appearance.lightColorScheme = store.appearance.colorScheme
                        store.appearance.darkColorScheme = .midnight
                    }
                }
                .listRowBackground(palette.surface)
            } header: {
                Text("明暗模式与日夜联动")
            }

            // 3. Theme Palettes (Single or Independent Light/Dark Pickers)
            if store.appearance.separateLightDarkThemes {
                Section("浅色模式主题（日间）") {
                    paletteRows(
                        selectedScheme: store.appearance.lightColorScheme,
                        previewDark: false
                    ) { chosen in
                        store.appearance.lightColorScheme = chosen
                        store.appearance.colorScheme = chosen
                    }
                }
                Section("深色模式主题（夜间）") {
                    paletteRows(
                        selectedScheme: store.appearance.darkColorScheme,
                        previewDark: true
                    ) { chosen in
                        store.appearance.darkColorScheme = chosen
                    }
                }
            } else {
                Section {
                    paletteRows(
                        selectedScheme: store.appearance.colorScheme,
                        previewDark: palette.isDark
                    ) { chosen in
                        store.appearance.colorScheme = chosen
                        store.appearance.lightColorScheme = chosen
                        store.appearance.darkColorScheme = chosen
                    }
                } header: {
                    Text("阅读主题风格（含配色、圆角与边框质感）")
                }
            }

            // 4. Typography & Scene-Wide Text Sizing
            Section {
                Picker("阅读字体", selection: $bindableStore.appearance.fontFamily) {
                    ForEach(HCFontFamily.allCases) { family in
                        Text(family.displayName).tag(family)
                    }
                }
                .onChange(of: store.appearance.fontFamily) { _, next in
                    HCHaptics.selection()
                    store.appearance.useAnthropicSerif = (next == .serif)
                }
                .listRowBackground(palette.surface)

                if store.appearance.fontFamily != palette.scheme.recommendedFontFamily {
                    Button {
                        HCHaptics.light()
                        let rec = palette.scheme.recommendedFontFamily
                        store.appearance.fontFamily = rec
                        store.appearance.useAnthropicSerif = (rec == .serif)
                    } label: {
                        Label(
                            "套用「\(palette.scheme.displayName)」推荐字体（\(palette.scheme.recommendedFontFamily.displayName)）",
                            systemImage: "sparkles"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.accent)
                    }
                    .listRowBackground(palette.surface)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("全局阅读字号")
                        Spacer()
                        Text(store.appearance.textSize.displayName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                    Picker("全局阅读字号", selection: $bindableStore.appearance.textSize) {
                        ForEach(HCTextSizeScale.allCases) { scale in
                            Text(scale.displayName).tag(scale)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: store.appearance.textSize) { _, _ in
                        HCHaptics.selection()
                    }
                }
                .padding(.vertical, 2)
                .listRowBackground(palette.surface)
            } header: {
                Text("字体与全局字号")
            } footer: {
                Text("字号将同时缩放 AI 回复正文与整个应用的系统列表、气泡与输入界面。")
            }

            // 5. Code Display Settings (Hermex CodeDisplaySettings parity)
            Section {
                Toggle(isOn: $bindableStore.appearance.wrapsCodeLines) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("代码块自动换行")
                        Text("关闭时保持等宽横向滚动，适合查看宽表格和对齐代码")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: store.appearance.wrapsCodeLines) { _, _ in
                    HCHaptics.selection()
                }
                .listRowBackground(palette.surface)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("代码块字号")
                        Spacer()
                        Text("\(Int(store.appearance.codeFontSize)) pt")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }
                    Slider(
                        value: $bindableStore.appearance.codeFontSize,
                        in: AppearancePreferences.codeFontSizeRange,
                        step: 1
                    )
                    .tint(palette.accent)
                }
                .padding(.vertical, 2)
                .listRowBackground(palette.surface)
            } header: {
                Text("代码块与 Diff 高亮")
            }

            // 6. Composer & Keyboard Preferences
            Section {
                Toggle(isOn: $bindableStore.appearance.returnKeySendsMessage) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("键盘发送 / 回车键直接发送")
                        Text("关闭后按回车仅换行，需点击发送按钮发出（macOS 支持 Shift+↩ 换行）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: store.appearance.returnKeySendsMessage) { _, _ in
                    HCHaptics.selection()
                }
                .listRowBackground(palette.surface)
            } header: {
                Text("输入与快捷键")
            }

            // 7. Assistant Icon Style, Brand Accent & Haptics
            Section("助手图标、光晕与触感") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("助手图标样式")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(store.appearance.assistantIconStyle.displayName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }

                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 8),
                            GridItem(.flexible(), spacing: 8),
                            GridItem(.flexible(), spacing: 8),
                        ],
                        spacing: 8
                    ) {
                        ForEach(HCAssistantIconStyle.allCases) { style in
                            let selected = store.appearance.assistantIconStyle == style
                            Button {
                                HCHaptics.selection()
                                store.appearance.assistantIconStyle = style
                            } label: {
                                VStack(spacing: 6) {
                                    HCBrandMark(size: 36, styleOverride: style)
                                    Text(style.displayName)
                                        .font(.caption2.weight(selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? palette.accent : palette.textPrimary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .padding(.horizontal, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(selected ? palette.accentSoft : palette.canvas.opacity(0.65))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .strokeBorder(
                                                    selected ? palette.accent : palette.border.opacity(0.55),
                                                    lineWidth: selected ? 1.4 : 0.7
                                                )
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("助手图标：\(style.displayName)")
                        }
                    }
                }
                .padding(.vertical, 4)
                .listRowBackground(palette.surface)

                VStack(alignment: .leading, spacing: 8) {
                    Text("徽标光晕点缀色")
                        .font(.subheadline)
                    HStack(spacing: 12) {
                        ForEach(HCBrandAccentPreset.allCases) { preset in
                            let isSelected = store.appearance.brandAccentPreset == preset
                            let swatchColor: Color = preset.hex.map { Color(token: RGBColorToken(hex: $0)) } ?? palette.accent
                            Button {
                                HCHaptics.selection()
                                store.appearance.brandAccentPreset = preset
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(swatchColor)
                                        .frame(width: 28, height: 28)
                                    if isSelected {
                                        Circle()
                                            .strokeBorder(palette.textPrimary, lineWidth: 2)
                                            .frame(width: 34, height: 34)
                                        Image(systemName: "checkmark")
                                            .hcScaledFont(size: 11, weight: .bold)
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(preset.displayName)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .listRowBackground(palette.surface)

                Toggle(isOn: $bindableStore.appearance.reduceGlassEffects) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("减少液态玻璃特效（省电模式）")
                        Text("关闭悬浮玻璃折射改用高对比实体纸面，适合低电量或偏爱纯粹视觉")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: store.appearance.reduceGlassEffects) { _, _ in
                    HCHaptics.selection()
                }
                .listRowBackground(palette.surface)

                Toggle(isOn: $bindableStore.hapticsEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("触觉反馈（震动）")
                        Text("发送消息、切换主题、置顶与按钮交互时提供 Taptic Engine 触感")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: store.hapticsEnabled) { _, enabled in
                    if enabled {
                        HCHaptics.medium()
                    }
                }
                .listRowBackground(palette.surface)
            }
        }
        .hcGroupedFormStyle()
        .navigationTitle("主题、字体与液态玻璃")
    }

    @ViewBuilder
    private func paletteRows(
        selectedScheme: HappyClawColorScheme,
        previewDark: Bool,
        onSelect: @escaping (HappyClawColorScheme) -> Void
    ) -> some View {
        ForEach(HappyClawColorScheme.allCases) { scheme in
            let selected = selectedScheme == scheme
            let previewTokens = HappyClawColorTokens.resolve(scheme: scheme, isDark: previewDark)
            Button {
                HCHaptics.selection()
                onSelect(scheme)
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
                        Circle()
                            .fill(Color(token: previewTokens.codeBackground))
                            .frame(width: 18, height: 18)
                            .overlay(Circle().strokeBorder(Color(token: previewTokens.border), lineWidth: 0.8))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(scheme.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text(scheme.subtitle)
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                            .foregroundStyle(palette.accent)
                    }
                }
            }
            .listRowBackground(palette.surface)
        }
    }
}

struct AccountSettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    var embeddedInSettingsWindow: Bool = false
    @State private var showSignOutConfirm = false

    private var pushCenter: APNsPushCenter { APNsPushCenter.shared }
    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }
    @State private var showQRScanner = false
    @State private var pendingScannedPairingLink: HCPairingLink?
    @State private var showServerLogin = false
    @State private var bookmarkURL = ""

    private var appVersionDisplay: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.3.0"
    }

    private var appBuildDisplay: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
    }

    var body: some View {
        @Bindable var bindableStore = store

        Form {
            Section("当前连接") {
                LabeledContent("当前账号", value: store.currentUser?.displayName ?? store.currentUser?.username ?? "未登录")
                LabeledContent("角色权限", value: store.currentUser?.role ?? "member")
                LabeledContent("服务端地址", value: store.serverURLString.isEmpty ? "未设置" : store.serverURLString)
                LabeledContent("连接模式", value: store.isDemoMode ? "Demo 体验模式" : "真实服务器")
                LabeledContent("WebSocket", value: store.wsConnected ? "已连接" : "重连中")
            }

            if !store.savedServerBookmarks.isEmpty {
                Section("切换已保存服务器") {
                    ForEach(store.savedServerBookmarks) { bookmark in
                        Button {
                            bookmarkURL = bookmark.serverURL
                            store.loginUsername = bookmark.username
                            store.authError = nil
                            showServerLogin = true
                        } label: {
                            Label("\(bookmark.username) · \(bookmark.serverURL)", systemImage: "server.rack")
                        }.frame(minHeight: 44).disabled(store.isSwitchingServer)
                    }
                }
            }
            Section("安全与设备配对") {
                NavigationLink("个人资料、密码与账号安全") { AccountSecurityView().id(store.systemIdentityGeneration) }.frame(minHeight: 44)
                Toggle(
                    isOn: Binding(
                        get: { appLock.isEnabled },
                        set: { next in
                            HCHaptics.selection()
                            Task {
                                let ok = await appLock.setEnabled(next)
                                if !ok, let err = appLock.lastError {
                                    store.showToast(err)
                                }
                            }
                        }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Face ID / Touch ID 应用锁")
                        Text("从后台返回 HappyClaw 时要求验证本机生物识别或密码")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(appLock.isUnlocking)

                if appLock.isEnabled {
                    Picker(
                        "离开后要求验证",
                        selection: Binding(
                            get: { appLock.lockDelay },
                            set: { next in
                                HCHaptics.selection()
                                // Lengthening the delay asks for Face ID / Touch ID first; on failure
                                // the picker stays on the previous value.
                                Task {
                                    let ok = await appLock.setLockDelay(next)
                                    if !ok, let err = appLock.lastError {
                                        store.showToast(err)
                                    }
                                }
                            }
                        )
                    ) {
                        ForEach(AppLockCoordinator.LockDelay.allCases) { delay in
                            Text(delay.title).tag(delay)
                        }
                    }
                    .frame(minHeight: 44)
                    .disabled(appLock.isUnlocking)
                }

                Button {
                    HCHaptics.light()
                    showQRScanner = true
                } label: {
                    Label("扫码配对或切换服务器", systemImage: "qrcode.viewfinder")
                }

                if !embeddedInSettingsWindow {
                    NavigationLink(value: PlatformDestination.voiceInput) {
                        let availability = HCVoiceEngineAvailability.evaluate(
                            engine: store.voicePreferences.engine,
                            serverConfigured: store.serverAudioTranscribeStatus.configured || store.isDemoMode,
                            offlineModelInstalled: nil
                        )
                        HStack {
                            Label("语音输入与离线模型", systemImage: "waveform.and.mic")
                            Spacer(minLength: 8)
                            if let badge = availability.badgeText {
                                HCStatusBadge(badge, tone: .warning)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityValue(availability.detail ?? store.voicePreferences.engine.displayName)
                    }
                }
            }

            Section {
                Toggle(isOn: $bindableStore.iCloudSyncEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("同步主题、服务器列表与草稿")
                        Text("经 Apple iCloud KVS 同步外观、常用服务器与各会话草稿")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: $bindableStore.iCloudKeychainEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("iCloud 钥匙串跨设备免登")
                        Text("端到端加密同步登录凭据；任一设备登出会撤销共享会话")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent("已同步服务器书签", value: "\(store.savedServerBookmarks.count)")
                if let syncedAt = store.lastCloudSyncAt {
                    LabeledContent("上次同步", value: syncedAt.formatted(date: .omitted, time: .shortened))
                }

                Button("立即同步 iCloud") {
                    store.syncWithCloudNow(showFeedback: true)
                }
                .disabled(!store.iCloudSyncEnabled)
            } header: {
                Text("iCloud 跨设备同步")
            } footer: {
                Text("隐私边界：聊天记录、记忆与工作区文件仅存于自托管 HappyClaw 服务端，绝不上传至 iCloud。")
            }

            Section("待处理角标") {
                Toggle("在 App 图标上显示待处理数", isOn: Binding(
                    get: { store.pendingBadgeEnabled },
                    set: { enabled in Task { await store.setPendingBadgeEnabled(enabled) } }
                )).frame(minHeight: 44).disabled(store.requestingBadgePermission)
                if store.requestingBadgePermission { ProgressView("正在请求角标权限…") }
                Text("仅申请标记权限，不开启远程推送。关闭后清零角标。")
                    .font(.caption).foregroundStyle(.secondary)
                if let error = store.domainErrors["badge"] {
                    Text(error).foregroundStyle(.red)
                    #if os(iOS)
                    Link("前往系统设置", destination: URL(string: UIApplication.openSettingsURLString)!).frame(minHeight: 44)
                    #endif
                }
            }

            #if os(iOS)
            HCLiveActivitySettingsSection(liveActivitiesEnabled: $bindableStore.liveActivitiesEnabled)
            #endif

            Section {
                LabeledContent("通知权限", value: pushCenter.authorizationState.rawValue)
                LabeledContent("设备令牌", value: pushCenter.maskedTokenPreview)
                if let statusMsg = pushCenter.lastRegistrationMessage {
                    Text(statusMsg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button {
                    Task { await store.enableAPNsPushNotifications() }
                } label: {
                    Label(
                        pushCenter.authorizationState == .authorized ? "重新同步 APNs 令牌" : "开启 APNs 远程推送",
                        systemImage: "bell.badge"
                    )
                }
                if let token = pushCenter.deviceTokenHex {
                    Button {
                        HCClipboard.copy(token)
                        store.showToast("已复制 APNs 设备令牌")
                    } label: {
                        Label("复制设备令牌（调试用）", systemImage: "doc.on.doc")
                    }
                }
            } header: {
                Text("APNs 远程推送")
            } footer: {
                Text("开启后将在长任务完成或需要回答 AskUserQuestion 时通过 APNs 唤醒设备并直达目标会话。")
            }

            Section {
                Button(role: .destructive) {
                    showSignOutConfirm = true
                } label: {
                    Text(store.isDemoMode ? "退出 Demo 并返回登录页" : "退出当前账号")
                        .frame(maxWidth: .infinity)
                }
            }

            Section("关于应用") {
                LabeledContent("版本号", value: appVersionDisplay)
                LabeledContent("构建号", value: appBuildDisplay)
            }
        }
        .hcGroupedFormStyle()
        .navigationTitle("账号与服务器设置")
        .sheet(isPresented: $showServerLogin, onDismiss: { store.cancelAuthentication() }) { ServerLoginView(serverURL: bookmarkURL) }
        .sheet(isPresented: $showQRScanner, onDismiss: {
            guard let link = pendingScannedPairingLink else { return }
            pendingScannedPairingLink = nil
            store.presentPairingLink(link)
        }) {
            QRPairingScannerSheet { link in
                pendingScannedPairingLink = link
            }
            .hcAdaptiveSheetFrame(minWidth: 440, idealWidth: 480, minHeight: 380, idealHeight: 460)
        }
        .confirmationDialog(
            store.isDemoMode ? "退出演示模式？" : "确认退出当前账号？",
            isPresented: $showSignOutConfirm,
            titleVisibility: .visible
        ) {
            Button(store.isDemoMode ? "退出 Demo" : "退出登录", role: .destructive) {
                Task { await store.signOut() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(store.isDemoMode
                ? "将返回服务器登录界面，不会清除已保存的真实服务器凭据。"
                : "将注销当前设备会话并清除本机保存的登录凭据。")
        }
        .task {
            await pushCenter.refreshAuthorizationStatus()
        }
    }
}

/// Native searchable List mapping 1:1 HappyClaw Web routes & APIs to iOS modules.
struct WebParityRegistryView: View {
    @Environment(\.hcPalette) private var palette
    @State private var searchText = ""

    var body: some View {
        List {
            ForEach(FeatureCategory.allCases, id: \.self) { category in
                let items = filteredFeatures(in: category)
                if !items.isEmpty {
                    Section {
                        ForEach(items) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Label(item.title, systemImage: item.systemImage)
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    HCStatusBadge(item.webRoute, tone: .accent)
                                }
                                Text("Web: \(item.webPageFile)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                Text("API: \(item.apiPrefix)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    } header: {
                        Text("\(category.rawValue) (\(items.count))")
                    }
                }
            }
        }
        .hcGroupedListStyle()
        .searchable(text: $searchText, prompt: "搜索页面、路由或 API 前缀")
        .navigationTitle("官网能力映射表")
    }

    private func filteredFeatures(in category: FeatureCategory) -> [WebFeatureDescriptor] {
        let base = FeatureRegistry.features(in: category)
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.title.lowercased().contains(q)
                || $0.webRoute.lowercased().contains(q)
                || $0.apiPrefix.lowercased().contains(q)
                || $0.webPageFile.lowercased().contains(q)
        }
    }
}

#if os(iOS)
private struct HCLiveActivitySettingsSection: View {
    @Binding var liveActivitiesEnabled: Bool
    @State private var systemActivitiesAuthorized = ActivityAuthorizationInfo().areActivitiesEnabled

    var body: some View {
        Section("实时活动与灵动岛") {
            Toggle("灵动岛汇总运行中的会话", isOn: $liveActivitiesEnabled).frame(minHeight: 44)
            if !systemActivitiesAuthorized {
                Text("系统当前未允许 HappyClaw 使用实时活动，请在系统设置中开启。")
                    .font(.caption)
                    .foregroundStyle(.orange)
                if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                    Link("前往系统设置开启实时活动", destination: settingsURL).frame(minHeight: 44)
                }
            }
            Text("默认开启（需构建内嵌实时活动小组件扩展）。开启后，所有运行中、待回答、异常与刚完成的会话自动聚合到同一个灵动岛；点击展开条目可直达对应会话，超过 90 秒未刷新将标记待同步，全部完成后保留约 3 分钟。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task {
            let info = ActivityAuthorizationInfo()
            systemActivitiesAuthorized = info.areActivitiesEnabled
            for await enabled in info.activityEnablementUpdates {
                systemActivitiesAuthorized = enabled
            }
        }
    }
}
#endif
