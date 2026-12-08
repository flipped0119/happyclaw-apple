import UIKit
import ImageIO
import SwiftUI
import Observation
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawKit

@MainActor
final class ShareViewController: UIViewController, UIAdaptivePresentationControllerDelegate {
    private var model: ShareModel?

    override func viewDidLoad() {
        super.viewDidLoad()
        let model = ShareModel(context: extensionContext)
        self.model = model
        isModalInPresentation = true
        let hosting = UIHostingController(rootView: ShareScreen(model: model))
        addChild(hosting); view.addSubview(hosting.view)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor), hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        hosting.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentationController?.delegate = self
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        model?.cancel()
    }
}

@MainActor @Observable
final class ShareModel {
    private static let maxImageCount = 10
    private static let maxSingleImageBytes = 10_000_000
    private static let maxCombinedPayloadBytes = 12_000_000
    nonisolated private static let maxInputFileBytes = 50_000_000

    let context: NSExtensionContext?
    var workspaces: [WorkspaceGroup] = []
    var sessions: [SessionInfo] = []
    var workspace = ""
    var session = ""
    var text = ""
    var images: [OutgoingImageAttachment] = []
    var warning: String?
    var error: String?
    var loading = true
    var sending = false
    var attemptedSend = false
    private var client: HappyClawAPIClient?
    private var credentials: ServerCredentials?
    private var generation = UUID()
    private let messageID = UUID().uuidString.lowercased()
    private var createdSessionID: String?
    private var didFinishExtension = false
    init(context: NSExtensionContext?) { self.context = context }

    func load() async {
        let current = generation
        defer { if generation == current { loading = false } }
        do {
            guard let credentials = KeychainStore.extensionStore()?.load() else {
                throw ShareError.message("请先打开 HappyClaw 登录，以同步分享凭据。Demo 模式不支持发送。")
            }
            let url: URL
            switch ServerURLPolicy.resolveSavedSession(serverURL: credentials.serverURL) {
            case let .allowed(resolvedURL, _):
                url = resolvedURL
            case let .requiresMigration(_, _, isBlockedByATS):
                if isBlockedByATS {
                    throw ShareError.message("已保存的服务器地址使用明文 http://，当前版本已收紧系统安全传输策略（ATS）。请先打开 HappyClaw 主 App 改用 https:// 或局域网/Tailscale 地址后重新登录。")
                }
                throw ShareError.message("已保存的服务器地址无效，请先打开 HappyClaw 主 App 重新登录。")
            }
            self.credentials = credentials
            let client = HappyClawAPIClient(baseURL: url, sessionToken: credentials.sessionToken)
            self.client = client
            var warnings: [String] = []
            var totalImagePayloadBytes = 0
            for item in context?.inputItems as? [NSExtensionItem] ?? [] {
                for provider in item.attachments ?? [] {
                    guard generation == current, !Task.isCancelled else { return }
                    if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                        guard images.count < Self.maxImageCount else {
                            warnings.append("一次最多分享 \(Self.maxImageCount) 张图片，已忽略多余图片。")
                            continue
                        }
                        let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true } ?? UTType.image.identifier
                        do {
                            let jpeg = try await Self.loadDownsampledImage(provider, type: type)
                            guard generation == current, !Task.isCancelled else { return }
                            let encoded = jpeg.base64EncodedString()
                            let encodedBytes = encoded.utf8.count
                            guard jpeg.count <= Self.maxSingleImageBytes,
                                  totalImagePayloadBytes + encodedBytes <= Self.maxCombinedPayloadBytes else {
                                warnings.append("部分图片超过单次分享大小限制（总计 12 MB），已跳过。")
                                continue
                            }
                            totalImagePayloadBytes += encodedBytes
                            images.append(OutgoingImageAttachment(data: encoded, mimeType: "image/jpeg", fileName: "shared-\(images.count + 1).jpg"))
                        } catch {
                            guard generation == current, !Task.isCancelled else { return }
                            warnings.append("部分图片读取失败：\(error.localizedDescription)")
                        }
                    } else {
                        var extracted: String?
                        var lastError: (any Error)?
                        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                            do {
                                extracted = try await Self.string(provider, type: UTType.url.identifier)
                            } catch {
                                lastError = error
                            }
                        }
                        if extracted == nil, provider.hasItemConformingToTypeIdentifier(UTType.text.identifier) {
                            do {
                                extracted = try await Self.string(provider, type: UTType.text.identifier)
                                lastError = nil
                            } catch {
                                lastError = error
                            }
                        }
                        guard generation == current, !Task.isCancelled else { return }
                        if let value = extracted, !value.isEmpty {
                            text += (text.isEmpty ? "" : "\n") + value
                        } else if let lastError {
                            warnings.append("部分分享内容读取失败：\(lastError.localizedDescription)")
                        }
                    }
                }
            }
            if !warnings.isEmpty {
                var uniqueWarnings: [String] = []
                for message in warnings where !uniqueWarnings.contains(message) {
                    uniqueWarnings.append(message)
                }
                self.warning = uniqueWarnings.joined(separator: "\n")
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
            didFinishExtension = true
            context?.completeRequest(returningItems: nil)
        } catch {
            guard generation == current, !Task.isCancelled else { return }
            self.error = "发送失败：\(error.localizedDescription)"
        }
    }
    func cancel() {
        generation = UUID()
        guard !didFinishExtension else { return }
        didFinishExtension = true
        context?.cancelRequest(withError: ShareError.message("已取消分享"))
    }
    nonisolated private static func downsampleImage(at url: URL) -> Data? {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let fileSize = values.fileSize,
           fileSize > maxInputFileBytes {
            return nil
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else { return nil }
        return autoreleasepool {
            UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.82)
        }
    }
    private static func loadDownsampledImage(_ provider: NSItemProvider, type: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? ShareError.message("无法读取图片"))
                    return
                }
                if let jpeg = Self.downsampleImage(at: url) {
                    continuation.resume(returning: jpeg)
                } else {
                    continuation.resume(throwing: ShareError.message("图片无法读取或尺寸过大"))
                }
            }
        }
    }
    private static func string(_ provider: NSItemProvider, type: String) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type, options: nil) { item, error in
                if let url = item as? URL {
                    continuation.resume(returning: url.isFileURL ? nil : url.absoluteString)
                } else if let text = item as? String {
                    continuation.resume(returning: text)
                } else if let attributed = item as? NSAttributedString {
                    continuation.resume(returning: attributed.string)
                } else if let data = item as? Data {
                    if type == UTType.url.identifier,
                       let url = URL(dataRepresentation: data, relativeTo: nil) {
                        continuation.resume(returning: url.isFileURL ? nil : url.absoluteString)
                    } else if let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if type == UTType.url.identifier, URL(string: trimmed)?.isFileURL == true {
                            continuation.resume(returning: nil)
                        } else {
                            continuation.resume(returning: text)
                        }
                    } else {
                        continuation.resume(throwing: ShareError.message("无法解码文本或链接内容"))
                    }
                } else {
                    continuation.resume(throwing: error ?? ShareError.message("无法读取文本或链接"))
                }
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
                if let warning = model.warning { Text(warning).font(.footnote).foregroundStyle(.orange).accessibilityLabel(warning) }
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
