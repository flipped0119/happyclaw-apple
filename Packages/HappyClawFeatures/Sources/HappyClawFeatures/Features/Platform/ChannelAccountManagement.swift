import SwiftUI
import CoreImage.CIFilterBuiltins
import HappyClawCore
import HappyClawKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private enum FeishuSetupMode: String, CaseIterable, Identifiable {
    case oneClickQR = "qr"
    case manual = "manual"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .oneClickQR: return "扫码一键创建"
        case .manual: return "手动填写凭据"
        }
    }
}

struct ChannelAccountEditor: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var provider = "feishu"
    @State private var feishuMode: FeishuSetupMode = .oneClickQR
    @State private var feishuBrand: FeishuBrand = .feishu
    @State private var name = ""
    @State private var credentials: [String: String] = [:]
    @State private var isDefault = false
    @State private var defaultWorkspaceJid = ""

    // Feishu one-click QR registration state
    @State private var registration: FeishuRegistration?
    @State private var createdAccount: ChannelAccountItem?
    @State private var isStartingRegistration = false
    @State private var registrationError: String?
    @State private var remainingSeconds: Int?
    @State private var copiedUserCode = false
    @State private var isSheetActive = true
    @State private var startAttempt = UUID()
    @State private var startTask: Task<Void, Never>?
    @State private var pollTask: Task<Void, Never>?
    @State private var countdownTask: Task<Void, Never>?

    private var fields: [(key: String, label: String)] {
        switch provider {
        case "feishu": [("appId", "App ID"), ("appSecret", "App Secret")]
        case "qq": [("appId", "App ID"), ("appSecret", "App Secret")]
        case "wecom": [("botId", "Bot ID"), ("secret", "Secret"), ("corpId", "Corp ID")]
        case "dingtalk": [("clientId", "Client ID"), ("clientSecret", "Client Secret")]
        case "telegram": [("botToken", "Bot Token")]
        case "discord": [("botToken", "Bot Token")]
        case "whatsapp": [("phoneNumber", "手机号（可选）")]
        default: []
        }
    }

    private static let providerOptions: [(id: String, label: String)] = [
        ("feishu", "飞书 / Lark"),
        ("telegram", "Telegram"),
        ("qq", "QQ"),
        ("wechat", "微信"),
        ("wecom", "企业微信"),
        ("dingtalk", "钉钉"),
        ("discord", "Discord"),
        ("whatsapp", "WhatsApp")
    ]

    var body: some View {
        NavigationStack {
            Form {
                ManagementError(key: "channelManage")

                Section("渠道类型") {
                    Picker("渠道", selection: $provider) {
                        ForEach(Self.providerOptions, id: \.id) { option in
                            Text(option.label).tag(option.id)
                        }
                    }
                    .onChange(of: provider) { _, newValue in
                        credentials = [:]
                        registrationError = nil
                        if newValue != "feishu" {
                            cancelActiveRegistrationIfNeeded()
                        }
                    }

                    if provider == "feishu" {
                        Picker("创建方式", selection: $feishuMode) {
                            ForEach(FeishuSetupMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: feishuMode) { _, newValue in
                            if newValue == .manual {
                                cancelActiveRegistrationIfNeeded()
                            }
                        }
                    }
                }

                if provider == "feishu" && feishuMode == .oneClickQR {
                    feishuOneClickSection
                } else {
                    manualCreateSection
                }
            }
            .navigationTitle(provider == "feishu" && feishuMode == .oneClickQR ? "新建飞书智能体" : "新建 IM 账号")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(registration?.status == .success ? "完成" : "取消") {
                        isSheetActive = false
                        cancelActiveRegistrationIfNeeded()
                        dismiss()
                    }
                    .frame(minHeight: 44)
                }
            }
            .onAppear {
                isSheetActive = true
            }
            .onDisappear {
                isSheetActive = false
                cancelActiveRegistrationIfNeeded()
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 540)
        #endif
    }

    // MARK: - Feishu One-Click QR Creation

    @ViewBuilder
    private var feishuOneClickSection: some View {
        if let reg = registration, reg.status == .success {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("飞书智能体已创建并接入")
                            .font(.headline)
                        Text(createdAccount?.name ?? (name.isEmpty ? "\(reg.brand.shortName)机器人" : name))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityIdentifier("feishu-qr-success-banner")

                if let consoleURLString = reg.eventConsoleUrl, let url = URL(string: consoleURLString) {
                    Link(destination: url) {
                        Label("前往\(reg.brand.shortName)开放平台补全事件订阅", systemImage: "arrow.up.right.square")
                            .frame(minHeight: 44)
                    }
                }
            }

            FeishuEventSubscriptionChecklistSection(brand: reg.brand, eventConsoleUrl: reg.eventConsoleUrl)

            Section {
                Button("完成并返回") {
                    dismiss()
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("feishu-qr-done-button")
            }
        } else {
            Section("飞书 / Lark 扫码一键创建") {
                Picker("平台版本", selection: $feishuBrand) {
                    ForEach(FeishuBrand.allCases) { brand in
                        Text(brand.displayName).tag(brand)
                    }
                }
                .disabled(registration != nil && !(registration?.status.isTerminal ?? true))

                TextField("备注名称（可选，如：研发助手机器人）", text: $name)
                    .disabled(registration != nil && !(registration?.status.isTerminal ?? true))

                if let nameProblem = ChannelAccountValidation.nameProblem(name, required: false) {
                    Text(nameProblem)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Text("无需手动复制 App ID / App Secret：点击下方按钮生成飞书授权码与二维码，扫码或在当前设备直接打开链接确认后，HappyClaw 会自动创建并连接机器人账号。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let registrationError, !registrationError.isEmpty {
                Section {
                    Text(registrationError)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

            if let reg = registration {
                feishuRegistrationStatusSection(reg)
            } else {
                Section {
                    Button {
                        launchFeishuRegistration()
                    } label: {
                        HStack {
                            Spacer()
                            if isStartingRegistration {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text("正在生成飞书二维码…")
                            } else {
                                Label("一键扫码创建\(feishuBrand.shortName)机器人", systemImage: "qrcode")
                            }
                            Spacer()
                        }
                        .frame(minHeight: 44)
                    }
                    .disabled(isStartingRegistration || ChannelAccountValidation.nameProblem(name, required: false) != nil)
                    .accessibilityIdentifier("feishu-qr-start-button")
                }
            }
        }
    }

    @ViewBuilder
    private func feishuRegistrationStatusSection(_ reg: FeishuRegistration) -> some View {
        Section("扫码授权") {
            switch reg.status {
            case .pending:
                VStack(alignment: .center, spacing: 12) {
                    if let qrData = reg.qrDataUrl, qrData.hasPrefix("data:image/") {
                        ChannelQRBitmap(dataURL: qrData)
                    } else if let verify = reg.verificationUrl, !verify.isEmpty {
                        ChannelQRCode(value: verify)
                    }

                    if let userCode = reg.userCode, !userCode.isEmpty {
                        HStack(spacing: 8) {
                            Text("授权码：\(userCode)")
                                .font(.headline.monospaced())
                                .textSelection(.enabled)
                            Button {
                                copyToPasteboard(userCode)
                                copiedUserCode = true
                            } label: {
                                Label(copiedUserCode ? "已复制" : "复制", systemImage: copiedUserCode ? "checkmark" : "doc.on.doc")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        if let remainingSeconds {
                            Text("等待\(reg.brand.shortName)扫码确认…（剩余 \(formatCountdown(remainingSeconds))）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else {
                            Text("等待\(reg.brand.shortName)扫码确认…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)

                if let verify = reg.verificationUrl, let url = URL(string: verify) {
                    Link(destination: url) {
                        Label("在本机直接打开\(reg.brand.shortName)授权页", systemImage: "safari")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }

                Button("取消本次扫码", role: .destructive) {
                    cancelActiveRegistrationIfNeeded()
                }
                .frame(minHeight: 44)

            case .creating:
                HStack(spacing: 10) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("扫码已确认，正在创建并保存机器人账号…")
                            .font(.subheadline.weight(.medium))
                        Text("正在同步凭据与建立长连接，请稍候。此时关闭弹窗仅停止状态轮询，不会中断服务端已开始的创建流程。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)

            case .expired, .denied, .error, .cancelled, .unknown:
                VStack(alignment: .leading, spacing: 8) {
                    Text(failureTitle(for: reg.status))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                    if let detail = reg.error, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    launchFeishuRegistration()
                } label: {
                    Label("重新生成二维码", systemImage: "arrow.clockwise")
                        .frame(minHeight: 44)
                }
                .disabled(isStartingRegistration || ChannelAccountValidation.nameProblem(name, required: false) != nil)

            case .success:
                EmptyView()
            }
        }
    }

    // MARK: - Manual Account Creation

    @ViewBuilder
    private var manualCreateSection: some View {
        let manualNameProblem = ChannelAccountValidation.nameProblem(name, required: true)
        Section("基本信息") {
            TextField("账号名称", text: $name)
            if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let manualNameProblem {
                Text(manualNameProblem)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if provider == "feishu" {
                Picker("平台版本", selection: $feishuBrand) {
                    ForEach(FeishuBrand.allCases) { brand in
                        Text(brand.displayName).tag(brand)
                    }
                }
            }

            Toggle("设为该渠道默认账号", isOn: $isDefault)

            if !store.workspaces.isEmpty {
                Picker("默认路由工作区", selection: $defaultWorkspaceJid) {
                    Text("不指定（沿用全局默认）").tag("")
                    ForEach(store.workspaces) { ws in
                        Text(ws.name).tag(ws.jid)
                    }
                }
            }
        }

        if !fields.isEmpty {
            Section("凭据") {
                ForEach(fields, id: \.key) { field in
                    SecureField(
                        field.label,
                        text: Binding(
                            get: { credentials[field.key] ?? "" },
                            set: { credentials[field.key] = $0 }
                        )
                    )
                    .autocorrectionDisabled()
                    .frame(minHeight: 44)
                }
            }
        }

        if provider == "wechat" || provider == "whatsapp" {
            Section {
                Text("创建后进入账号详情，开始二维码授权。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section {
            Button("创建渠道账号") {
                Task {
                    var payload = credentials.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    if provider == "feishu" {
                        payload["domain"] = feishuBrand.rawValue
                    }
                    let ok = await store.managementAction(key: "channelManage") { client in
                        try await client.createChannelAccount(
                            provider: provider,
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            credentials: payload,
                            isDefault: isDefault ? true : nil,
                            defaultWorkspaceJid: defaultWorkspaceJid.isEmpty ? nil : defaultWorkspaceJid
                        )
                    }
                    if ok { dismiss() }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .disabled(manualNameProblem != nil || store.workflowBusyKeys.contains("channelManage"))
        }
    }

    // MARK: - Registration Lifecycle

    private func launchFeishuRegistration() {
        guard !isStartingRegistration else { return }
        startTask?.cancel()
        let attempt = UUID()
        startAttempt = attempt
        isStartingRegistration = true
        startTask = Task { @MainActor in
            await startFeishuRegistration(attempt: attempt)
        }
    }

    private func startFeishuRegistration(attempt: UUID) async {
        stopTimers(cancelStart: false)
        registrationError = nil
        copiedUserCode = false
        isStartingRegistration = true
        defer {
            if startAttempt == attempt {
                isStartingRegistration = false
                startTask = nil
            }
        }

        let generation = store.systemIdentityGeneration
        if let previous = registration, previous.status == .pending {
            registration = nil
            remainingSeconds = nil
            await store.cancelFeishuAppRegistration(id: previous.id)
            guard !Task.isCancelled,
                  startAttempt == attempt,
                  isSheetActive,
                  provider == "feishu",
                  feishuMode == .oneClickQR,
                  store.isCurrentGeneration(generation) else {
                return
            }
        }

        do {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let created = try await store.startFeishuAppRegistration(
                brand: feishuBrand,
                name: trimmedName.isEmpty ? nil : trimmedName
            )
            guard !Task.isCancelled,
                  startAttempt == attempt,
                  isSheetActive,
                  provider == "feishu",
                  feishuMode == .oneClickQR,
                  store.isCurrentGeneration(generation) else {
                if created.status == .pending, store.isCurrentGeneration(generation) {
                    Task {
                        await store.cancelFeishuAppRegistration(id: created.id)
                    }
                }
                return
            }
            registration = created
            startCountdown(expiresAt: created.expiresAt)
            startPolling(registrationId: created.id, intervalSeconds: max(created.interval ?? 2, 2))
        } catch is CancellationError {
            return
        } catch let apiError as HappyClawAPIError {
            guard !Task.isCancelled,
                  startAttempt == attempt,
                  isSheetActive,
                  provider == "feishu",
                  feishuMode == .oneClickQR,
                  store.isCurrentGeneration(generation) else { return }
            if case let .serverError(status, _, code) = apiError,
               status == 429 || code == "too_many_registrations" {
                registrationError = "当前正在进行的飞书扫码任务过多（最多 3 个），请取消旧任务或等待过期后重试。"
            } else {
                registrationError = apiError.localizedDescription
            }
        } catch {
            guard !Task.isCancelled,
                  startAttempt == attempt,
                  isSheetActive,
                  provider == "feishu",
                  feishuMode == .oneClickQR,
                  store.isCurrentGeneration(generation) else { return }
            registrationError = error.localizedDescription
        }
    }

    private func startPolling(registrationId: String, intervalSeconds: Int) {
        pollTask?.cancel()
        let generation = store.systemIdentityGeneration
        pollTask = Task { @MainActor in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(intervalSeconds))
                } catch {
                    return
                }
                guard !Task.isCancelled, store.isCurrentGeneration(generation) else { return }
                do {
                    let result = try await store.pollFeishuAppRegistration(id: registrationId, current: registration)
                    guard !Task.isCancelled, store.isCurrentGeneration(generation) else { return }
                    registrationError = nil
                    if let current = registration {
                        registration = current.mergingPolled(result.registration)
                    } else {
                        registration = result.registration
                    }
                    if let account = result.account {
                        createdAccount = account
                    }
                    if result.registration.status.isTerminal {
                        stopTimers(cancelStart: false)
                        return
                    }
                } catch let apiError as HappyClawAPIError {
                    guard !Task.isCancelled, store.isCurrentGeneration(generation) else { return }
                    if case .unauthorized = apiError {
                        registrationError = apiError.localizedDescription
                        stopTimers(cancelStart: false)
                        return
                    }
                    if case let .serverError(status, _, _) = apiError, status == 404 {
                        registrationError = "本次扫码会话已过期或服务已重启，请重新生成二维码。"
                        if let current = registration {
                            registration = FeishuRegistration(id: current.id, status: .expired, brand: current.brand)
                        }
                        stopTimers(cancelStart: false)
                        return
                    }
                    registrationError = apiError.localizedDescription
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, store.isCurrentGeneration(generation) else { return }
                    registrationError = error.localizedDescription
                }
            }
        }
    }

    private func startCountdown(expiresAt: String?) {
        countdownTask?.cancel()
        guard let expiresAt, let expiryDate = parseISO8601Date(expiresAt) else {
            remainingSeconds = nil
            return
        }
        remainingSeconds = max(0, Int(expiryDate.timeIntervalSinceNow.rounded(.down)))
        countdownTask = Task { @MainActor in
            while !Task.isCancelled {
                let left = max(0, Int(expiryDate.timeIntervalSinceNow.rounded(.down)))
                remainingSeconds = left
                if left <= 0 { return }
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
            }
        }
    }

    private func stopTimers(cancelStart: Bool = true) {
        if cancelStart {
            startTask?.cancel()
            startTask = nil
            startAttempt = UUID()
            isStartingRegistration = false
        }
        pollTask?.cancel()
        pollTask = nil
        countdownTask?.cancel()
        countdownTask = nil
    }

    private func cancelActiveRegistrationIfNeeded() {
        stopTimers()
        guard let active = registration, active.status == .pending else {
            return
        }
        let id = active.id
        registration = nil
        remainingSeconds = nil
        Task {
            await store.cancelFeishuAppRegistration(id: id)
        }
    }

    private func failureTitle(for status: FeishuRegistrationStatus) -> String {
        switch status {
        case .expired: return "二维码已过期"
        case .denied: return "已拒绝飞书授权"
        case .cancelled: return "已取消本次创建"
        case .error: return "创建飞书机器人失败"
        default: return "创建未完成"
        }
    }

    private func formatCountdown(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        return String(format: "%d:%02d", m, s)
    }

    private func parseISO8601Date(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private func copyToPasteboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

struct FeishuEventSubscriptionChecklistSection: View {
    let brand: FeishuBrand
    var eventConsoleUrl: String? = nil

    var body: some View {
        Section("飞书事件订阅检查清单") {
            Text("基础收消息事件（im.message.receive_v1）已自动就绪；如需完整支持卡片回传、群聊自动发现与撤回同步，请在\(brand.shortName)开放平台「事件与回调」中勾选以下事件并发布版本：")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(FeishuEventSubscriptionItem.manualSubscriptions) { event in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(event.title)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(event.eventKey)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Text(event.purpose)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }

            let target = eventConsoleUrl ?? brand.consoleBaseURL
            if let url = URL(string: target) {
                Link(destination: url) {
                    Label("打开\(brand.shortName)开放平台", systemImage: "safari")
                }
            }
        }
    }
}

struct ChannelAccountDetail: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let item: ChannelAccountItem

    @State private var detail: ChannelAccountItem?
    @State private var onboarding: HCJSON = .null
    @State private var pairing: HCJSON = .null
    @State private var code = ""
    @State private var deleting = false
    @State private var confirmingLogout = false
    @State private var testPassed = false
    @State private var isSavingPatch = false

    // Editable settings state
    @State private var editName = ""
    @State private var editIsDefault = false
    @State private var editDefaultWorkspaceJid = ""
    @State private var editFeishuBrand: FeishuBrand = .feishu
    @State private var showCredentialReplace = false
    @State private var newCredentials: [String: String] = [:]
    @State private var hydratedEdits = false

    private var liveItem: ChannelAccountItem {
        store.channelAccounts.first(where: { $0.id == item.id }) ?? detail ?? item
    }

    private var credentialFields: [(key: String, label: String)] {
        switch liveItem.provider {
        case "feishu", "qq": [("appId", "App ID"), ("appSecret", "App Secret")]
        case "wecom": [("botId", "Bot ID"), ("secret", "Secret"), ("corpId", "Corp ID")]
        case "dingtalk": [("clientId", "Client ID"), ("clientSecret", "Client Secret")]
        case "telegram", "discord": [("botToken", "Bot Token")]
        default: []
        }
    }

    var body: some View {
        Form {
            ManagementError(key: "channelManage")

            Section("实时状态") {
                LabeledContent("渠道", value: ImBindingPolicy.channelDisplayName(liveItem.provider))
                LabeledContent("连接状态") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor(liveItem.effectiveStatus))
                            .frame(width: 8, height: 8)
                        Text(statusLabel(liveItem.effectiveStatus))
                    }
                }
                if let authStatus = liveItem.authStatus, !authStatus.isEmpty {
                    LabeledContent("授权状态", value: authStatus)
                }
                if liveItem.provider == "feishu" {
                    LabeledContent("平台版本", value: liveItem.feishuBrand.displayName)
                }
                if let connectedAt = liveItem.connectedAt, !connectedAt.isEmpty {
                    LabeledContent("最近连接", value: connectedAt)
                }
                if let lastError = liveItem.lastError, !lastError.isEmpty {
                    Text(lastError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            if store.canManageCapabilities {
                let editNameProblem = ChannelAccountValidation.nameProblem(editName, required: true)
                Section("账号与默认路由配置") {
                    TextField("账号名称", text: $editName)
                        .accessibilityIdentifier("channel-detail-name-field")
                    if !editName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let editNameProblem {
                        Text(editNameProblem)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    Toggle("设为该渠道默认账号", isOn: $editIsDefault)

                    if !store.workspaces.isEmpty {
                        Picker("默认路由工作区", selection: $editDefaultWorkspaceJid) {
                            Text("不指定（沿用全局默认）").tag("")
                            ForEach(store.workspaces) { ws in
                                Text(ws.name).tag(ws.jid)
                            }
                        }
                    }

                    if liveItem.provider == "feishu" {
                        Picker("平台版本", selection: $editFeishuBrand) {
                            ForEach(FeishuBrand.allCases) { brand in
                                Text(brand.displayName).tag(brand)
                            }
                        }
                    }

                    if !credentialFields.isEmpty {
                        Toggle("替换凭据 / 密钥", isOn: $showCredentialReplace)
                        if showCredentialReplace {
                            ForEach(credentialFields, id: \.key) { field in
                                SecureField(
                                    "新 \(field.label)（留空保留原值）",
                                    text: Binding(
                                        get: { newCredentials[field.key] ?? "" },
                                        set: { newCredentials[field.key] = $0 }
                                    )
                                )
                                .autocorrectionDisabled()
                                .frame(minHeight: 44)
                            }
                        }
                    }

                    Button {
                        Task { await saveSettingsPatch() }
                    } label: {
                        HStack {
                            Spacer()
                            if isSavingPatch {
                                ProgressView().padding(.trailing, 6)
                                Text("正在保存…")
                            } else {
                                Text("保存账号配置")
                            }
                            Spacer()
                        }
                        .frame(minHeight: 44)
                    }
                    .disabled(isSavingPatch || editNameProblem != nil)
                    .accessibilityIdentifier("channel-detail-save-button")
                }

                Section("连接控制") {
                    Button("测试连接") { Task { testPassed = await action(.test) } }
                        .frame(minHeight: 44)
                    if testPassed {
                        Text("连接测试通过").foregroundStyle(.green)
                    }

                    Button(liveItem.enabled ? "停用账号" : "启用账号") {
                        Task { _ = await action(.toggle) }
                    }
                    .frame(minHeight: 44)

                    if liveItem.effectiveStatus == "connected" || liveItem.effectiveStatus == "connecting" {
                        Button("断开连接") {
                            Task { _ = await action(.disconnect) }
                        }
                        .frame(minHeight: 44)
                    }

                    if liveItem.provider == "wechat" || liveItem.provider == "whatsapp" {
                        Button("开始二维码授权") { Task { _ = await action(.onboard) } }.frame(minHeight: 44)
                        Button("刷新授权状态") { Task { _ = await action(.status) } }.frame(minHeight: 44)
                        if !onboarding["status"].string.isEmpty {
                            Text("授权状态：\(onboarding["status"].string)")
                        }
                        if let url = URL(string: onboarding["qrcodeUrl"].string) {
                            ChannelQRCode(value: url.absoluteString)
                            Link("打开授权二维码链接", destination: url).frame(minHeight: 44)
                        }
                        if onboarding["qrDataUrl"].string.hasPrefix("data:image/") {
                            ChannelQRBitmap(dataURL: onboarding["qrDataUrl"].string)
                        }
                        if onboarding["needsVerifyCode"].bool {
                            SecureField("微信验证码", text: $code)
                            Button("提交微信验证码") { Task { _ = await action(.verify); code = "" } }.frame(minHeight: 44)
                        }
                        if !onboarding["error"].string.isEmpty { Text(onboarding["error"].string).foregroundStyle(.red) }

                        Button("退出登录并清除授权", role: .destructive) {
                            confirmingLogout = true
                        }
                        .frame(minHeight: 44)
                    }

                    if liveItem.provider != "feishu" {
                        Button("生成配对码") { Task { _ = await action(.pair) } }.frame(minHeight: 44)
                        if !pairing["code"].string.isEmpty {
                            Text("配对码：\(pairing["code"].string)").textSelection(.enabled)
                            Text("有效期：5 分钟，仅可使用一次").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                if liveItem.provider == "feishu" {
                    FeishuEventSubscriptionChecklistSection(brand: liveItem.feishuBrand)
                }

                Section {
                    if liveItem.isLegacyDefault == true {
                        PermissionNotice(text: "旧版默认账号不可删除，可停用")
                    } else {
                        Button("删除渠道账号", role: .destructive) { deleting = true }
                            .frame(minHeight: 44)
                    }
                }
            } else {
                PermissionNotice()
            }
        }
        .disabled(store.workflowBusyKeys.contains("channelManage"))
        .navigationTitle(liveItem.name)
        .confirmationDialog("删除渠道账号？存在绑定时服务端会拒绝。", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除账号", role: .destructive) { Task { if await action(.delete) { dismiss() } } }
        }
        .confirmationDialog("退出登录并清除授权？之后需重新扫码登录。", isPresented: $confirmingLogout, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { Task { _ = await action(.logout) } }
        }
        .task { await reload() }
    }

    private func syncEditFields(from account: ChannelAccountItem) {
        editName = account.name
        editIsDefault = account.isDefault ?? false
        editDefaultWorkspaceJid = account.defaultWorkspaceJid ?? ""
        editFeishuBrand = account.feishuBrand
        hydratedEdits = true
    }

    private func reload() async {
        if !hydratedEdits {
            syncEditFields(from: liveItem)
        }
        do {
            let refreshed = try await store.refreshChannelAccountDetail(id: item.id)
            detail = refreshed
            syncEditFields(from: refreshed)
        } catch {
            store.domainErrors["channelManage"] = error.localizedDescription
        }
    }

    private func saveSettingsPatch() async {
        isSavingPatch = true
        defer { isSavingPatch = false }
        store.domainErrors["channelManage"] = nil

        var creds: [String: String] = [:]
        if showCredentialReplace {
            for (k, v) in newCredentials {
                let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { creds[k] = trimmed }
            }
        }
        if liveItem.provider == "feishu" && editFeishuBrand != liveItem.feishuBrand {
            creds["domain"] = editFeishuBrand.rawValue
        }

        let wsPatch: OptionalPatchValue<String> = editDefaultWorkspaceJid.isEmpty ? .clear : .set(editDefaultWorkspaceJid)
        let patch = ChannelAccountPatch(
            name: editName.trimmingCharacters(in: .whitespacesAndNewlines),
            isDefault: editIsDefault,
            defaultWorkspaceJid: wsPatch,
            credentials: creds.isEmpty ? nil : creds
        )
        do {
            let updated = try await store.updateChannelAccount(id: liveItem.id, patch: patch)
            detail = updated
            syncEditFields(from: updated)
            showCredentialReplace = false
            newCredentials = [:]
        } catch {
            store.domainErrors["channelManage"] = error.localizedDescription
        }
    }

    private func action(_ action: ChannelAction) async -> Bool {
        guard !store.isDemoMode, let client = store.apiClient else {
            store.domainErrors["channelManage"] = "Demo 不支持 IM 账号操作，请连接服务器"
            return false
        }
        let generation = store.systemIdentityGeneration
        guard let value = await store.managementValue(key: "channelManage", operation: {
            try await client.channelAction(id: item.id, action: action, code: code)
        }) else { return false }
        if case .object = value["onboarding"] { onboarding = value["onboarding"] }
        if action == .pair { pairing = value }
        if action != .delete { await reload() }
        guard store.isCurrentGeneration(generation) else { return false }
        await store.loadCapabilitiesIfNeeded(force: true)
        return true
    }

    private func statusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "connected": return .green
        case "connecting", "reconnecting": return .orange
        case "error": return .red
        default: return .secondary
        }
    }

    private func statusLabel(_ status: String) -> String {
        switch status.lowercased() {
        case "connected": return "已连接"
        case "connecting": return "连接中"
        case "reconnecting": return "重连中"
        case "disconnected": return "未连接"
        case "disabled": return "已停用"
        case "error": return "异常"
        default: return status
        }
    }
}

struct ChannelQRCode: View {
    let value: String
    @State private var bitmap: ChatBitmap?
    var body: some View {
        Group {
            if let bitmap {
                bitmap.image.resizable().interpolation(.none).scaledToFit().frame(maxWidth: 240).padding().background(.white)
            }
        }
        .accessibilityLabel("渠道授权二维码，请用另一台设备扫描")
        .task(id: value) {
            let image = await Task.detached(priority: .userInitiated) { ChannelQRRenderer.render(value) }.value
            guard !Task.isCancelled else { return }
            bitmap = image
        }
    }
}

struct ChannelQRBitmap: View {
    let dataURL: String
    @State private var bitmap: ChatBitmap?
    var body: some View {
        Group {
            if let bitmap {
                bitmap.image.resizable().interpolation(.none).scaledToFit().frame(maxWidth: 240).padding(8).background(.white).clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
        .accessibilityLabel("渠道授权二维码")
        .task(id: dataURL) {
            let image = await Task.detached(priority: .userInitiated) {
                guard let comma = dataURL.firstIndex(of: ","),
                      let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])) else { return nil as ChatBitmap? }
                return ChatImageCodec.bitmap(from: data, cacheKey: dataURL, maxDimension: 1024)
            }.value
            guard !Task.isCancelled else { return }
            bitmap = image
        }
    }
}

private enum ChannelQRRenderer {
    static func render(_ value: String) -> ChatBitmap? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        guard let output = filter.outputImage, let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return ChatBitmap(cgImage: image)
    }
}
