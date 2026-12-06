import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

struct ServerLoginView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    private enum Field: Hashable {
        case serverURL, username, password, twoFactor
    }

    @State private var serverURL: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var twoFactorCode: String = ""
    @State private var showQRScanner: Bool = false
    @FocusState private var focusedField: Field?

    private var canSubmitPassword: Bool {
        !serverURL.trimmingCharacters(in: .whitespaces).isEmpty
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.isEmpty
    }

    private var canUsePasskey: Bool {
        !serverURL.trimmingCharacters(in: .whitespaces).isEmpty && !store.isAuthenticatingPasskey
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 10) {
                        HCBrandMark(size: 58)
                        Text("HappyClaw")
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .foregroundStyle(palette.textPrimary)
                        Text("原生 iOS 工作台 · Liquid Glass & iPhone Duo")
                            .font(.footnote)
                            .foregroundStyle(palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .listRowBackground(Color.clear)
                }

                if !store.savedServerBookmarks.isEmpty && store.mfaChallenge == nil {
                    Section {
                        ForEach(store.savedServerBookmarks) { bookmark in
                            Button {
                                serverURL = bookmark.serverURL
                                username = bookmark.username
                                focusedField = .password
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "icloud")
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
                                    Image(systemName: "arrow.up.left")
                                        .font(.caption)
                                        .foregroundStyle(palette.textMuted)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    store.removeServerBookmark(bookmark)
                                } label: {
                                    Label("移除", systemImage: "trash")
                                }
                            }
                        }
                    } header: {
                        Text("已同步服务器（iCloud）")
                    }
                }

                if store.mfaChallenge == nil {
                    Section("连接服务器") {
                        TextField("https://happyclaw.example.com", text: $serverURL)
                            #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .textContentType(.URL)
                            #endif
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .serverURL)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .username }

                        TextField("用户名", text: $username)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .textContentType(.username)
                            #endif
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .username)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .password }

                        SecureField("密码", text: $password)
                            #if os(iOS)
                            .textContentType(.password)
                            #endif
                            .focused($focusedField, equals: .password)
                            .submitLabel(.go)
                            .onSubmit {
                                guard canSubmitPassword else { return }
                                Task { await store.signIn(serverURL: serverURL, username: username, password: password) }
                            }
                    }
                } else {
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
                                Task { await store.submitTwoFactor(code: twoFactorCode) }
                            }
                    } header: {
                        Text("两步验证（2FA）")
                    } footer: {
                        Text("请输入身份验证器中的 6 位验证码或一次性恢复码。")
                    }
                }

                if let error = store.authError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(palette.danger)
                    }
                }

                Section {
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
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(store.mfaChallenge == nil ? !canSubmitPassword : twoFactorCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    .listRowBackground(Color.clear)

                    if store.mfaChallenge == nil {
                        Button {
                            HCHaptics.light()
                            showQRScanner = true
                        } label: {
                            Label("扫码 / 配对链接一键登录", systemImage: "qrcode.viewfinder")
                                .fontWeight(.semibold)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        .listRowBackground(Color.clear)

                        Button {
                            Task { await store.signInWithPasskey(serverURL: serverURL) }
                        } label: {
                            HStack(spacing: 8) {
                                if store.isAuthenticatingPasskey {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "person.badge.key.fill")
                                }
                                Text("使用通行密钥登录（Face ID）")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(!canUsePasskey)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        .listRowBackground(Color.clear)
                    } else {
                        Button("返回账号密码登录", role: .cancel) {
                            store.mfaChallenge = nil
                            twoFactorCode = ""
                        }
                        .frame(maxWidth: .infinity)
                    }
                } footer: {
                    if store.mfaChallenge == nil {
                        Text("通行密钥登录仅需填写 HTTPS 服务器地址，并要求该域名配置了 Apple 关联域名（AASA）。")
                    }
                }

                Section("外观配色") {
                    Picker("主题色", selection: Binding(
                        get: { store.appearance.colorScheme },
                        set: { store.appearance.colorScheme = $0 }
                    )) {
                        ForEach(HappyClawColorScheme.allCases) { scheme in
                            Text(scheme.displayName).tag(scheme)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            store.enterDemoMode()
                        }
                    } label: {
                        Label("进入全功能本地 Demo 体验", systemImage: "sparkles")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .sensoryFeedback(.selection, trigger: store.appearance.colorScheme)
            .sheet(isPresented: $showQRScanner) {
                QRPairingScannerSheet { link in
                    store.presentPairingLink(link)
                }
            }
            .onAppear {
                if serverURL.isEmpty && !store.serverURLString.isEmpty {
                    serverURL = store.serverURLString
                }
                if serverURL.isEmpty, let first = store.savedServerBookmarks.first {
                    serverURL = first.serverURL
                    username = first.username
                }
            }
        }
    }
}
