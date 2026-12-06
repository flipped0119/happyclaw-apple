import SwiftUI
import CoreImage.CIFilterBuiltins
import HappyClawCore
import HappyClawKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct ChannelAccountEditor: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var provider = "telegram"
    @State private var name = ""
    @State private var credentials: [String: String] = [:]
    private var fields: [String] {
        switch provider {
        case "feishu", "qq": ["appId", "appSecret"]
        case "wecom": ["botId", "secret", "corpId"]
        case "dingtalk": ["clientId", "clientSecret"]
        case "telegram", "discord": ["botToken"]
        case "whatsapp": ["phoneNumber"]
        default: []
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                ManagementError(key: "channelManage")
                TextField("账号名称", text: $name)
                Picker("渠道", selection: $provider) {
                    ForEach(["feishu", "telegram", "qq", "wechat", "wecom", "dingtalk", "discord", "whatsapp"], id: \.self) { Text($0).tag($0) }
                }.onChange(of: provider) { _, _ in credentials = [:] }
                ForEach(fields, id: \.self) { key in SecureField(key, text: Binding(get: { credentials[key] ?? "" }, set: { credentials[key] = $0 })).autocorrectionDisabled().frame(minHeight: 44) }
                if provider == "wechat" || provider == "whatsapp" { Text("创建后进入账号详情，开始二维码授权。") }
                Button("创建渠道账号") { Task {
                    if await store.managementAction(key: "channelManage", operation: { try await $0.createChannelAccount(provider: provider, name: name, credentials: credentials.filter { !$0.value.isEmpty }) }) { dismiss() }
                } }.frame(minHeight: 44).disabled(name.isEmpty || store.workflowBusyKeys.contains("channelManage"))
            }.navigationTitle("新建 IM 账号").toolbar { Button("取消") { dismiss() }.frame(minHeight: 44) }
        }
    }
}
struct ChannelAccountDetail: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let item: ChannelAccountItem
    @State private var account: HCJSON = .null
    @State private var onboarding: HCJSON = .null
    @State private var pairing: HCJSON = .null
    @State private var code = ""
    @State private var deleting = false
    @State private var testPassed = false
    var body: some View {
        Form {
            ManagementError(key: "channelManage")
            LabeledContent("渠道", value: item.provider)
            LabeledContent("连接状态", value: account["status"].string.isEmpty ? item.status : account["status"].string)
            LabeledContent("授权状态", value: account["auth_status"].string)
            if !account["last_error"].string.isEmpty { Text(account["last_error"].string).foregroundStyle(.red) }
            if store.canManageCapabilities {
                Button("测试连接") { Task { testPassed = await action(.test) } }.frame(minHeight: 44)
                if testPassed { Text("连接测试通过").foregroundStyle(.green) }
                Button(account["enabled"].bool ? "停用账号" : "启用账号") { Task { _ = await action(.toggle) } }.frame(minHeight: 44)
                if item.provider == "wechat" || item.provider == "whatsapp" {
                    Button("开始二维码授权") { Task { _ = await action(.onboard) } }.frame(minHeight: 44)
                    Button("刷新授权状态") { Task { _ = await action(.status) } }.frame(minHeight: 44)
                    Text(onboarding["status"].string)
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
                }
                if item.provider != "feishu" {
                    Button("生成配对码") { Task { _ = await action(.pair) } }.frame(minHeight: 44)
                    if !pairing["code"].string.isEmpty { Text("配对码：\(pairing["code"].string)").textSelection(.enabled); Text("有效期：5 分钟，仅可使用一次") }
                }
                if account["is_legacy_default"].bool { PermissionNotice(text: "旧版默认账号不可删除，可停用") }
                else { Button("删除渠道账号", role: .destructive) { deleting = true }.frame(minHeight: 44) }
            } else { PermissionNotice() }
        }.disabled(store.workflowBusyKeys.contains("channelManage"))
        .navigationTitle(item.name)
        .confirmationDialog("删除渠道账号？存在绑定时服务端会拒绝。", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除账号", role: .destructive) { Task { if await action(.delete) { dismiss() } } }
        }.task { await reload() }
    }
    private func reload() async {
        guard !store.isDemoMode, let client = store.apiClient else { return }
        if let value = await store.managementValue(key: "channelManage", operation: { try await client.channelAccount(id: item.id) }) { account = value }
    }
    private func action(_ action: ChannelAction) async -> Bool {
        guard !store.isDemoMode, let client = store.apiClient else { store.domainErrors["channelManage"] = "Demo 不支持 IM 账号操作，请连接服务器"; return false }
        let generation = store.systemIdentityGeneration
        guard let value = await store.managementValue(key: "channelManage", operation: { try await client.channelAction(id: item.id, action: action, code: code) }) else { return false }
        if case .object = value["account"] { account = value["account"] }
        if case .object = value["onboarding"] { onboarding = value["onboarding"] }
        if action == .pair { pairing = value }
        if action != .delete { await reload() }
        guard store.isCurrentGeneration(generation) else { return false }
        await store.loadCapabilitiesIfNeeded(force: true)
        return true
    }
}

private struct ChannelQRCode: View {
    let value: String
    @State private var bitmap: ChatBitmap?
    var body: some View {
        Group {
            if let bitmap {
                bitmap.image.resizable().interpolation(.none).scaledToFit().frame(maxWidth: 240).padding().background(.white)
            }
        }.accessibilityLabel("渠道授权二维码，请用另一台设备扫描")
            .task(id: value) {
                let image = await Task.detached(priority: .userInitiated) { ChannelQRRenderer.render(value) }.value
                guard !Task.isCancelled else { return }
                bitmap = image
            }
    }
}
private struct ChannelQRBitmap: View {
    let dataURL: String
    @State private var bitmap: ChatBitmap?
    var body: some View {
        Group {
            if let bitmap { bitmap.image.resizable().interpolation(.none).scaledToFit().frame(maxWidth: 240) }
        }.accessibilityLabel("渠道授权二维码")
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
