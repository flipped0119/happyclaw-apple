import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawKit

struct AccountSecurityView: View {
    @Environment(AppStore.self) private var store
    @State private var choosingAvatar = false
    @State private var displayName = ""
    @State private var emoji = ""
    @State private var password = ""
    @State private var newPassword = ""
    @State private var confirmation = ""
    @State private var code = ""
    @State private var mfa: HCJSON = .null
    @State private var enrolment: HCJSON = .null
    @State private var recovery: [String] = []
    @State private var passkeys: HCJSON = .null
    @State private var sessions: HCJSON = .null
    @State private var passkeyName = "iPhone 通行密钥"
    @State private var deletingPasskey: HCJSON?
    @State private var revokingSession: HCJSON?
    @State private var togglingMFA = false
    @State private var changingPassword = false
    #if os(iOS)
    @State private var registration = PasskeyRegistrationCoordinator()
    @State private var registrationAttempt = UUID()
    #endif
    private var browserURL: URL? { URL(string: store.serverURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/settings") }
    var body: some View {
        Form {
            ManagementError(key: "security")
            ManagementError(key: "security2fa")
            ManagementError(key: "securityPasskeys")
            ManagementError(key: "securitySessions")
            if !store.canManageCapabilities { PermissionNotice() }
            if store.isDemoMode { PermissionNotice(text: "Demo 账号安全操作不可用，请连接服务器") }
            Section("个人资料") {
                TextField("显示名", text: $displayName)
                TextField("头像表情", text: $emoji)
                Button("上传头像图片") { choosingAvatar = true }.frame(minHeight: 44)
                Text("支持 JPG、PNG、GIF、WebP，最大 3 MB。").font(.caption)
                Button("保存个人资料") { Task { await saveProfile(useEmoji: false) } }.frame(minHeight: 44).disabled(displayName.utf16.count > 64 || emoji.utf16.count > 8)
                Button("使用表情头像（移除图片）") { Task { await saveProfile(useEmoji: true) } }.frame(minHeight: 44).disabled(emoji.isEmpty || emoji.utf16.count > 8)
            }
            Section("身份验证") {
                SecureField("当前密码（安全操作需要）", text: $password).textContentType(.password)
                SecureField("验证码或恢复码", text: $code)
                Text("密码与验证码仅用于本次安全操作，不保存到本机。") .font(.caption)
            }
            Section("修改密码") {
                SecureField("新密码", text: $newPassword).textContentType(.newPassword)
                SecureField("再次输入新密码", text: $confirmation).textContentType(.newPassword)
                Button("修改密码并注销其他设备") { changingPassword = true }.frame(minHeight: 44)
                    .disabled(password.isEmpty || newPassword != confirmation || !(8...128).contains(newPassword.utf16.count))
            }
            Section("两步验证") {
                LabeledContent("状态", value: mfa["enabled"].bool ? "已开启" : "未开启")
                if mfa["enabled"].bool { LabeledContent("剩余恢复码", value: String(mfa["recovery_codes_remaining"].int)) }
                if !mfa["enabled"].bool {
                    Button("准备开启 2FA") { Task {
                        guard let client = store.apiClient else { return }
                        if let value = await store.managementValue(key: "security", operation: { try await client.setupTwoFactor() }) { enrolment = value }
                    } }.frame(minHeight: 44)
                    if !enrolment["secret"].string.isEmpty {
                        Text("将下列密钥添加到身份验证器，再输入首个验证码确认。")
                        Text(enrolment["secret"].string).textSelection(.enabled).privacySensitive()
                        if let url = URL(string: enrolment["otpauth_uri"].string) { Link("在身份验证器中添加", destination: url).frame(minHeight: 44) }
                        Button("确认开启 2FA") { togglingMFA = true }.frame(minHeight: 44).disabled(password.isEmpty || code.isEmpty)
                    }
                } else {
                    Button("关闭 2FA", role: .destructive) { togglingMFA = true }.frame(minHeight: 44).disabled(password.isEmpty || code.isEmpty)
                }
                if !recovery.isEmpty {
                    Text("请安全保存恢复码，仅在本次开启后显示。")
                    Text(recovery.joined(separator: "\n")).textSelection(.enabled).privacySensitive()
                    Button("已保存，隐藏恢复码") { recovery = [] }.frame(minHeight: 44)
                }
            }
            Section("通行密钥") {
                ForEach(passkeys["passkeys"].array, id: \.self) { key in
                    VStack(alignment: .leading) {
                        Text(key["name"].string)
                        Text("最近使用：\(key["last_used_at"].string)").font(.caption)
                        Button("删除 \(key["name"].string)", role: .destructive) { deletingPasskey = key }.frame(minHeight: 44).disabled(password.isEmpty)
                    }
                }
                #if os(iOS)
                TextField("新通行密钥名称", text: $passkeyName)
                Button("添加通行密钥") { Task { await addPasskey() } }.frame(minHeight: 44).disabled(password.isEmpty || passkeyName.isEmpty || passkeyName.utf16.count > 64)
                Text("原生注册需要服务器域名配置 Apple 关联域名；失败后可在浏览器中添加。") .font(.caption)
                #endif
                if let browserURL { Link("在浏览器中添加通行密钥", destination: browserURL).frame(minHeight: 44) }
                if !passkeys["unavailable_reason"].string.isEmpty { Text("服务器通行密钥状态：\(passkeys["unavailable_reason"].string)").font(.caption) }
            }
            Section("登录设备") {
                ForEach(sessions["sessions"].array, id: \.self) { session in
                    VStack(alignment: .leading) {
                        Text(session["is_current"].bool ? "当前设备" : "其他设备")
                        Text(session["user_agent"].string).font(.caption)
                        Text("\(session["ip_address"].string) · \(session["last_active_at"].string)").font(.caption)
                        Button("注销此设备", role: .destructive) { revokingSession = session }.frame(minHeight: 44)
                    }
                }
                Button("刷新安全状态") { Task { await reload() } }.frame(minHeight: 44)
            }
        }
        .disabled(store.isDemoMode || !store.canManageCapabilities || store.workflowBusyKeys.contains("security"))
        .navigationTitle("账号与安全")
        .fileImporter(isPresented: $choosingAvatar, allowedContentTypes: [.image]) { result in
            let generation = store.systemIdentityGeneration
            Task { await uploadAvatar(result, generation: generation) }
        }
        .task { displayName = store.currentUser?.displayName ?? ""; emoji = store.currentUser?.avatarEmoji ?? ""; await reload() }
        .onDisappear { password = ""; newPassword = ""; confirmation = ""; code = ""; enrolment = .null; recovery = []
            #if os(iOS)
            registrationAttempt = UUID(); registration.cancel()
            #endif
        }
        .confirmationDialog("修改密码将注销其他设备，确认继续？", isPresented: $changingPassword, titleVisibility: .visible) {
            Button("确认修改密码") { Task { if await store.changeAccountPassword(current: password, new: newPassword) { password = ""; newPassword = ""; confirmation = ""; await reload() } } }
        }
        .confirmationDialog(mfa["enabled"].bool ? "关闭两步验证？" : "开启两步验证并注销其他设备？", isPresented: $togglingMFA, titleVisibility: .visible) {
            Button("确认") { Task {
                guard let client = store.apiClient else { return }
                let enable = !mfa["enabled"].bool
                if let result = await store.managementValue(key: "security", operation: { try await client.setTwoFactor(enabled: enable, password: password, code: code) }) {
                    recovery = result["recovery_codes"].array.map(\.string); enrolment = .null; code = ""; await reload()
                }
            } }
        }
        .confirmationDialog("删除通行密钥？", isPresented: Binding(get: { deletingPasskey != nil }, set: { if !$0 { deletingPasskey = nil } }), titleVisibility: .visible) {
            Button("删除通行密钥", role: .destructive) { if let key = deletingPasskey { Task {
                if await store.managementAction(key: "security", operation: { try await $0.deletePasskey(id: key["id"].string, password: password) }) { await reload() }
            } } }
        }
        .confirmationDialog("注销此登录设备？", isPresented: Binding(get: { revokingSession != nil }, set: { if !$0 { revokingSession = nil } }), titleVisibility: .visible) {
            Button("注销设备", role: .destructive) { if let session = revokingSession { Task {
                if await store.managementAction(key: "security", operation: { try await $0.revokeLoginSession(id: session["shortId"].string) }) {
                    if session["is_current"].bool { await store.signOut() } else { await reload() }
                }
            } } }
        }
    }
    private func saveProfile(useEmoji: Bool) async {
        let generation = store.systemIdentityGeneration
        if await store.managementAction(key: "security", operation: { client in
            try await client.updateProfile(displayName: displayName, emoji: emoji, useEmoji: useEmoji)
        }), store.isCurrentGeneration(generation), let client = store.apiClient {
            if let me = await store.managementValue(key: "security", operation: { try await client.me() }) { store.currentUser = me.user; store.showToast("个人资料已保存") }
        }
    }
    private func uploadAvatar(_ result: Result<URL, any Error>, generation: UUID) async {
        do {
            let url = try result.get(); let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let resource = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
            guard (resource.fileSize ?? 0) <= 3 * 1024 * 1024 else { throw ManagementLogic.ValidationError("头像图片不能超过 3 MB") }
            let mime = resource.contentType?.preferredMIMEType ?? ""
            guard ["image/jpeg", "image/png", "image/gif", "image/webp"].contains(mime) else { throw ManagementLogic.ValidationError("请选择 JPG、PNG、GIF 或 WebP 图片") }
            let data = try Data(contentsOf: url)
            guard store.isCurrentGeneration(generation), let client = store.apiClient else { return }
            if let user = await store.managementValue(key: "security", operation: { try await client.uploadAccountAvatar(data: data, mimeType: mime) }) {
                store.currentUser = user; store.showToast("头像已更新")
            }
        } catch { if store.isCurrentGeneration(generation) { store.domainErrors["security"] = error.localizedDescription } }
    }
    private func reload() async {
        guard !store.isDemoMode, store.canManageCapabilities, let client = store.apiClient else { return }
        let generation = store.systemIdentityGeneration
        if let value = await store.managementValue(key: "security2fa", operation: { try await client.securityState(.twoFactor) }) { mfa = value }
        guard store.isCurrentGeneration(generation) else { return }
        if let value = await store.managementValue(key: "securityPasskeys", operation: { try await client.securityState(.passkeys) }) { passkeys = value }
        guard store.isCurrentGeneration(generation) else { return }
        if let value = await store.managementValue(key: "securitySessions", operation: { try await client.securityState(.sessions) }) { sessions = value }
    }
    #if os(iOS)
    private func addPasskey() async {
        guard let client = store.apiClient else { return }
        let generation = store.systemIdentityGeneration
        let attempt = registrationAttempt
        let result = await store.managementValue(key: "security") {
            let options = try await client.passkeyRegistrationOptions(password: password, code: code)
            guard store.isCurrentGeneration(generation), registrationAttempt == attempt else { throw CancellationError() }
            let response = try await registration.register(options: options)
            guard store.isCurrentGeneration(generation), registrationAttempt == attempt else { throw CancellationError() }
            try await client.registerPasskey(response: response, name: passkeyName)
            return true
        }
        guard store.isCurrentGeneration(generation), result == true else { return }
        await reload()
    }
    #endif
}
