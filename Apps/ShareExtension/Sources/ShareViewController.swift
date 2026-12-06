import UIKit
import ImageIO
import SwiftUI
import Observation
import UniformTypeIdentifiers
import HappyClawKit

@MainActor
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let model = ShareModel(context: extensionContext)
        let hosting = UIHostingController(rootView: ShareScreen(model: model))
        addChild(hosting); view.addSubview(hosting.view)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor), hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        hosting.didMove(toParent: self)
    }
}

@MainActor @Observable
final class ShareModel {
    let context: NSExtensionContext?
    var workspaces: [WorkspaceGroup] = []
    var sessions: [SessionInfo] = []
    var workspace = ""
    var session = ""
    var text = ""
    var images: [OutgoingImageAttachment] = []
    var error: String?
    var loading = true
    var sending = false
    var attemptedSend = false
    private var client: HappyClawAPIClient?
    private var credentials: ServerCredentials?
    private var generation = UUID()
    private let messageID = UUID().uuidString.lowercased()
    private var createdSessionID: String?
    init(context: NSExtensionContext?) { self.context = context }

    func load() async {
        let current = generation
        defer { if generation == current { loading = false } }
        do {
            guard let credentials = KeychainStore.extensionStore()?.load(), let url = URL(string: credentials.serverURL) else {
                throw ShareError.message("请先打开 HappyClaw 登录，以同步分享凭据。Demo 模式不支持发送。")
            }
            self.credentials = credentials
            let client = HappyClawAPIClient(baseURL: url, sessionToken: credentials.sessionToken)
            self.client = client
            for item in context?.inputItems as? [NSExtensionItem] ?? [] {
                for provider in item.attachments ?? [] {
                    if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                        guard images.count < 10 else { throw ShareError.message("一次最多分享 10 张图片。") }
                        let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true } ?? UTType.image.identifier
                        let data = try await Self.data(provider, type: type)
                        guard generation == current, !Task.isCancelled else { return }
                        let jpeg = await Task.detached(priority: .userInitiated) { Self.downsampleImage(data) }.value
                        guard generation == current, !Task.isCancelled else { return }
                        guard let jpeg, jpeg.count <= 10_000_000 else {
                            throw ShareError.message("图片无法读取或超过 10 MB，请缩小后重试。")
                        }
                        images.append(OutgoingImageAttachment(data: jpeg.base64EncodedString(), mimeType: "image/jpeg", fileName: "shared-\(images.count + 1).jpg"))
                    } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                        let value = try await Self.string(provider, type: UTType.url.identifier)
                        guard generation == current, !Task.isCancelled else { return }
                        text += (text.isEmpty ? "" : "\n") + value
                    } else if provider.hasItemConformingToTypeIdentifier(UTType.text.identifier) {
                        let value = try await Self.string(provider, type: UTType.text.identifier)
                        guard generation == current, !Task.isCancelled else { return }
                        text += (text.isEmpty ? "" : "\n") + value
                    }
                }
            }
            let workspaces = try await client.fetchWorkspaces()
            guard generation == current, !Task.isCancelled else { return }
            self.workspaces = workspaces
            workspace = workspaces.first?.jid ?? ""
            await loadSessions()
        } catch {
            guard generation == current, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    func loadSessions() async {
        let current = generation; let target = workspace
        session = ""; sessions = []; createdSessionID = nil
        guard let client, !target.isEmpty else { return }
        do {
            let sessions = try await client.fetchSessions(workspaceJid: target)
            guard generation == current, workspace == target, !Task.isCancelled else { return }
            self.sessions = sessions
        } catch {
            guard generation == current, workspace == target, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    func send() async {
        guard !sending, !workspace.isEmpty, let client else { return }
        let current = generation; let target = workspace
        // The extension can outlive logout/server switching in the main app. Never use the retired token.
        guard KeychainStore.extensionStore()?.load() == credentials else {
            error = "登录状态已改变，请取消分享并重新打开。"; return
        }
        attemptedSend = true
        sending = true; error = nil
        defer { if generation == current { sending = false } }
        do {
            let id: String
            if session.isEmpty {
                if let createdSessionID { id = createdSessionID }
                else {
                    let created = try await client.createSession(workspaceJid: target)
                    guard generation == current, !Task.isCancelled else { return }
                    guard KeychainStore.extensionStore()?.load() == credentials else { throw ShareError.message("登录状态已改变，请重新分享。") }
                    createdSessionID = created.id; id = created.id
                }
            } else { id = session }
            guard generation == current, KeychainStore.extensionStore()?.load() == credentials, !Task.isCancelled else {
                throw ShareError.message("登录状态已改变，请重新分享。")
            }
            _ = try await client.sendMessage(workspaceJid: target, sessionId: id, content: text,
                                             attachments: images, clientMessageId: messageID)
            guard generation == current, !Task.isCancelled else { return }
            guard KeychainStore.extensionStore()?.load() == credentials else { throw ShareError.message("登录状态已改变，请重新分享。") }
            context?.completeRequest(returningItems: nil)
        } catch {
            guard generation == current, !Task.isCancelled else { return }
            self.error = "发送失败：\(error.localizedDescription)"
        }
    }
    func cancel() { generation = UUID(); context?.cancelRequest(withError: ShareError.message("已取消分享")) }
    nonisolated private static func downsampleImage(_ data: Data) -> Data? {
        guard data.count <= 15_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85)
    }
    private static func data(_ provider: NSItemProvider, type: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? ShareError.message("无法读取图片")) }
            }
        }
    }
    private static func string(_ provider: NSItemProvider, type: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, error in
                if let url = item as? URL { continuation.resume(returning: url.absoluteString) }
                else if let text = item as? String { continuation.resume(returning: text) }
                else { continuation.resume(throwing: error ?? ShareError.message("无法读取文本或链接")) }
            }
        }
    }
}
private enum ShareError: LocalizedError, Sendable {
    case message(String)
    var errorDescription: String? { switch self { case let .message(text): return text } }
}
private struct ShareScreen: View {
    @Bindable var model: ShareModel
    var body: some View {
        NavigationStack {
            Form {
                if model.loading { ProgressView("正在读取分享内容…") }
                if let error = model.error { Text(error).foregroundStyle(.red).accessibilityLabel(error) }
                Section("发送到") {
                    Picker("工作区", selection: $model.workspace) {
                        ForEach(model.workspaces) { Text($0.name).tag($0.jid) }
                    }
                    Picker("会话", selection: $model.session) {
                        Text("新会话").tag("")
                        ForEach(model.sessions) { Text($0.name).tag($0.id) }
                    }
                }.disabled(model.sending || model.loading || model.attemptedSend)
                Section("分享内容") {
                    TextEditor(text: $model.text).frame(minHeight: 120).accessibilityLabel("分享文本与链接")
                    if !model.images.isEmpty { Text("已附加 \(model.images.count) 张图片") }
                }.disabled(model.sending || model.attemptedSend)
                Button("发送到 HappyClaw") { Task { await model.send() } }
                    .frame(minHeight: 44).accessibilityLabel("发送到 HappyClaw")
                    .disabled(model.loading || model.sending || model.workspace.isEmpty || (model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.images.isEmpty))
                if model.sending { ProgressView("正在发送…") }
            }.navigationTitle("分享到 HappyClaw")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { model.cancel() }.frame(minHeight: 44) } }
        }
        .task { await model.load() }
        .onChange(of: model.workspace) { _, _ in Task { await model.loadSessions() } }
    }
}
