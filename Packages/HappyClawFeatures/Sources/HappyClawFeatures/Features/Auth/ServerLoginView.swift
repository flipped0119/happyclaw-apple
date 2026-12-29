import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawDiagnostics
import HappyClawKit

/// Modern 3-mode HappyClaw Apple login page featuring a dedicated Passkey experience
/// (Face ID / Touch ID with zero-config ASWebAuthenticationSession fallback for self-hosted HTTPS),
/// Persona-style QR pairing, and classic username/password + 2FA login.
struct ServerLoginView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.hcPalette) private var palette

    private enum LoginMethod: String, CaseIterable, Identifiable {
        case password
        case passkey
        case qrCode

        var id: String { rawValue }
        var title: String {
            switch self {
            case .password: return "账号密码"
            case .passkey: return "通行密钥"
            case .qrCode: return "扫码配对"
            }
        }
    }

    private enum Field: Hashable {
        case serverURL, username, password, twoFactor
    }

    private var method: LoginMethod {
        get { LoginMethod(rawValue: store.loginMethod) ?? .password }
        nonmutating set { store.loginMethod = newValue.rawValue }
    }
    @State private var serverURL: String
    private var username: String {
        get { store.loginUsername }
        nonmutating set { store.loginUsername = newValue }
    }
    @State private var password: String = ""
    @State private var twoFactorCode: String = ""
    @State private var showQRScanner: Bool = false
    @State private var pendingScannedPairingLink: HCPairingLink?
    @State private var isProbingServer: Bool = false
    @State private var probeResult: HappyClawAPIClient.ServerProbeResult?
    @FocusState private var focusedField: Field?

    init(serverURL: String = "") {
        _serverURL = State(initialValue: serverURL)
    }

    private var atsBlockedReason: String? {
        ServerURLPolicy.evaluate(serverURL)?.blockedMessage
    }

    private var canSubmitPassword: Bool {
        !serverURL.trimmingCharacters(in: .whitespaces).isEmpty
            && atsBlockedReason == nil
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.isEmpty
    }

    private var canUsePasskey: Bool {
        !serverURL.trimmingCharacters(in: .whitespaces).isEmpty && !store.isAuthenticatingPasskey
    }

    private func triggerPasswordSignIn() {
        focusedField = nil
        if let blocked = atsBlockedReason {
            store.authError = blocked
            return
        }
        HCHaptics.medium()
        Task { await store.signIn(serverURL: serverURL, username: username, password: password) }
    }

    var body: some View {
        @Bindable var bindableStore = store
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 10) {
                        HCBrandMark(size: 58)
                        Text("HappyClaw")
                            .hcScaledFont(size: 28, weight: .bold, design: .rounded)
                            .foregroundStyle(palette.textPrimary)
                        Text("个人 AI 助手与多端工作台")
                            .font(.footnote)
                            .foregroundStyle(palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .listRowBackground(Color.clear)
                }

                if store.mfaChallenge == nil {
                    Section {
                        Picker("登录方式", selection: $bindableStore.loginMethod) {
                            ForEach(LoginMethod.allCases) { item in
                                Text(item.title).tag(item.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: method) { _, _ in
                            HCHaptics.selection()
                            store.authError = nil
                        }
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        .listRowBackground(Color.clear)
                    }
                }

                if !store.sharedData.preferences.savedServerBookmarks.isEmpty && store.mfaChallenge == nil && method != .qrCode {
                    Section("已保存服务器") {
                        ForEach(store.sharedData.preferences.savedServerBookmarks) { bookmark in
                            Button {
                                HCHaptics.light()
                                serverURL = bookmark.serverURL
                                username = bookmark.username
                                if method == .password {
                                    focusedField = .password
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "server.rack")
                                        .foregroundStyle(palette.accent)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(bookmark.displayHost)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(palette.textPrimary)
                                        Text(bookmark.username)
                                            .font(.caption)
                                            .foregroundStyle(palette.textSecondary)
                                    }
                                    Spacer()
                                    if serverURL == bookmark.serverURL {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(palette.accent)
                                    } else {
                                        Image(systemName: "arrow.up.left")
                                            .font(.caption)
                                            .foregroundStyle(palette.textMuted)
                                    }
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    store.sharedData.preferences.removeServerBookmark(bookmark)
                                } label: {
                                    Label("移除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                if store.mfaChallenge != nil {
                    twoFactorSection
                } else {
                    switch method {
                    case .passkey:
                        passkeyLoginSection
                    case .qrCode:
                        qrPairingSection
                    case .password:
                        passwordLoginSection(username: $bindableStore.loginUsername)
                    }
                }

                if let error = store.authError {
                    let advice = HCConnectionDiagnosticAdvice.diagnose(serverURL: serverURL, errorDescription: error)
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(advice.headline, systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.danger)
                            Text(advice.actionHint)
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                            Text(error)
                                .font(.caption2.monospaced())
                                .foregroundStyle(palette.textMuted)
                        }
                        .padding(.vertical, 2)
                    } header: {
                        Text("连接诊断建议")
                    }
                }

                Section("外观配色") {
                    Picker("主题色", selection: Binding(
                        get: { store.sharedData.preferences.appearance.colorScheme },
                        set: { next in
                            HCHaptics.selection()
                            store.sharedData.preferences.appearance.colorScheme = next
                        }
                    )) {
                        ForEach(HappyClawColorScheme.allCases) { scheme in
                            Text(scheme.displayName).tag(scheme)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section {
                    Button {
                        HCHaptics.light()
                        store.enterDemoMode()
                    } label: {
                        Label("进入全功能本地 Demo 体验", systemImage: "sparkles")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .disabled(store.isSwitchingServer)
            .safeAreaInset(edge: .bottom) {
                if store.isSwitchingServer {
                    Button("取消连接") { store.cancelAuthentication() }.frame(minHeight: 44)
                }
            }
            .hcGroupedFormStyle()
            .scrollDismissesKeyboard(.interactively)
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
            .toolbar {
                if case .connected = store.connectionState {
                    HCSheetClose { store.cancelAuthentication(); dismiss() }
                }
            }
            .onChange(of: store.connectionState) { _, state in
                if case .connected = state { dismiss() }
            }
            .onAppear {
                if serverURL.isEmpty && !store.serverURLString.isEmpty {
                    serverURL = store.serverURLString
                } else if serverURL.isEmpty, let first = store.sharedData.preferences.savedServerBookmarks.first {
                    serverURL = first.serverURL
                    username = first.username
                }
            }
        }
    }

    // MARK: - Dedicated Passkey Login Section

    @ViewBuilder
    private var passkeyLoginSection: some View {
        Section {
            VStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(palette.accentSoft)
                        .frame(width: 56, height: 56)
                    Image(systemName: "person.badge.key.fill")
                        .hcScaledFont(size: 26, weight: .semibold)
                        .foregroundStyle(palette.accent)
                }
                Text("通行密钥免密登录")
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Text("无需输入用户名、密码或 2FA，直接使用本机 Face ID / Touch ID 与 iCloud 钥匙串通行密钥一键登入。")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)

            TextField("https://happyclaw.example.com", text: $serverURL)
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .textContentType(.URL)
                #endif
                .autocorrectionDisabled()
                .focused($focusedField, equals: .serverURL)
                .submitLabel(.go)
                .onSubmit {
                    guard canUsePasskey else { return }
                    HCHaptics.medium()
                    Task { await store.signInWithPasskey(serverURL: serverURL) }
                }
        } header: {
            Text("服务器地址（HTTPS）")
        } footer: {
            Text("优先调用原生通行密钥；自托管域名未配置 Apple AASA 时，将自动通过系统安全认证窗唤起 Safari 通行密钥并回传一次性配对码。")
        }

        Section {
            Button {
                HCHaptics.medium()
                focusedField = nil
                Task { await store.signInWithPasskey(serverURL: serverURL) }
            } label: {
                HStack(spacing: 8) {
                    if store.isAuthenticatingPasskey {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: "faceid")
                    }
                    Text(store.isAuthenticatingPasskey ? "正在验证通行密钥…" : "使用通行密钥登录")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!canUsePasskey)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - Dedicated QR Pairing Section

    @ViewBuilder
    private var qrPairingSection: some View {
        Section {
            VStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(palette.accentSoft)
                        .frame(width: 56, height: 56)
                    Image(systemName: "qrcode.viewfinder")
                        .hcScaledFont(size: 26, weight: .semibold)
                        .foregroundStyle(palette.accent)
                }
                Text("扫描网页端二维码快速配对")
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Text("打开 HappyClaw 网页端「设置 → 安全 → Apple 客户端扫码配对」，生成 120 秒一次性二维码后扫描或粘贴配对链接。")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }

        Section {
            Button {
                HCHaptics.medium()
                showQRScanner = true
            } label: {
                Label("打开扫码器 / 粘贴配对链接", systemImage: "qrcode.viewfinder")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - Password & 2FA Sections

    @ViewBuilder
    private func passwordLoginSection(username: Binding<String>) -> some View {
        Section {
            TextField("服务器地址", text: $serverURL, prompt: Text(verbatim: "https://happyclaw.example.com"))
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .textContentType(.URL)
                #endif
                .autocorrectionDisabled()
                .focused($focusedField, equals: .serverURL)
                .submitLabel(.next)
                .onSubmit { focusedField = .username }
                .onChange(of: serverURL) { _, _ in
                    probeResult = nil
                }
                .accessibilityLabel("服务器地址")
                .accessibilityIdentifier("login-server-url")

            if let blocked = atsBlockedReason {
                Label(blocked, systemImage: "xmark.shield.fill")
                    .font(.caption)
                    .foregroundStyle(palette.danger)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("login-ats-blocked")
            }

            TextField("用户名", text: username)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .textContentType(.username)
                #endif
                .autocorrectionDisabled()
                .focused($focusedField, equals: .username)
                .submitLabel(.next)
                .onSubmit { focusedField = .password }
                .accessibilityLabel("用户名")
                .accessibilityIdentifier("login-username")

            SecureField("密码", text: $password)
                #if os(iOS)
                .textContentType(.password)
                #endif
                .focused($focusedField, equals: .password)
                .submitLabel(.go)
                .onSubmit {
                    guard canSubmitPassword else { return }
                    triggerPasswordSignIn()
                }
                .accessibilityLabel("密码")
                .accessibilityIdentifier("login-password")

            HStack {
                Button {
                    HCHaptics.light()
                    focusedField = nil
                    Task {
                        isProbingServer = true
                        probeResult = await store.probeServerConnection(serverURL: serverURL)
                        isProbingServer = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isProbingServer {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.caption)
                        }
                        Text(isProbingServer ? "正在检测服务器…" : "测试服务器连通性")
                            .font(.subheadline)
                    }
                }
                .disabled(
                    serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || isProbingServer
                        || atsBlockedReason != nil
                )
                .accessibilityIdentifier("login-probe-button")

                Spacer()

                if let probe = probeResult {
                    if probe.reachable {
                        Label(
                            probe.supportsApplePasskeyBridge ? "已连通 · 增强版" : "已连通 · 标准版",
                            systemImage: "checkmark.circle.fill"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.success)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("login-probe-reachable")
                    } else {
                        Label("连接失败", systemImage: "xmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.danger)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("login-probe-unreachable")
                    }
                }
            }
            if let probe = probeResult, probe.reachable && !probe.initialized {
                Text("该服务器尚未完成初始化，请先在浏览器中完成设置")
                    .font(.footnote).foregroundStyle(palette.warning)
                Button("在浏览器中完成设置") {
                    if let url = URL(string: serverURL) { openURL(url) }
                }.frame(minHeight: 44)
            }
            if let probe = probeResult, !probe.reachable, let detail = probe.errorMessage {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(palette.danger)
            }
        } header: {
            Text("连接服务器")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("不写协议时，局域网与 Tailscale 地址用 HTTP，公网域名用 HTTPS。")
                if !store.serverURLString.isEmpty {
                    Text("登录成功后替换当前账号；失败则保留。")
                }
            }
        }

        Section {
            Button {
                triggerPasswordSignIn()
            } label: {
                Text("连接并登录")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!canSubmitPassword)
            .accessibilityIdentifier("login-submit-button")
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder
    private var twoFactorSection: some View {
        Section {
            TextField("6 位动态验证码或恢复码", text: $twoFactorCode)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .textContentType(.oneTimeCode)
                #endif
                .autocorrectionDisabled()
                .focused($focusedField, equals: .twoFactor)
                .submitLabel(.go)
                .onSubmit {
                    guard !twoFactorCode.isEmpty else { return }
                    HCHaptics.medium()
                    Task { await store.submitTwoFactor(code: twoFactorCode) }
                }
        } header: {
            Text("两步验证（2FA）")
        } footer: {
            Text("请输入身份验证器中的 6 位验证码或一次性恢复码。")
        }

        Section {
            Button {
                HCHaptics.medium()
                Task { await store.submitTwoFactor(code: twoFactorCode) }
            } label: {
                Text("验证并登录")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(twoFactorCode.trimmingCharacters(in: .whitespaces).isEmpty)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowBackground(Color.clear)

            Button("返回账号密码登录", role: .cancel) {
                store.mfaChallenge = nil
                twoFactorCode = ""
            }
            .frame(maxWidth: .infinity)
        }
    }
}
