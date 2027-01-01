import UIKit
import ImageIO
import LocalAuthentication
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
    var isLocked = false
    var loading = true
    var sending = false
    var attemptedSend = false
    private var client: HappyClawAPIClient?
    private var credentials: ServerCredentials?
    private var authenticatedContext: HCAuthContextBox?
    private var authorizedLockState: HCAppLockState?
    private var generation = UUID()
    private let messageID = UUID().uuidString.lowercased()
    private var createdSessionID: String?
    private var didFinishExtension = false
    private var loadTask: Task<Void, Never>?
    private var sessionsTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?

    private let lockGate: HCShareExtensionLockGate

    init(context: NSExtensionContext?, lockGate: HCShareExtensionLockGate? = nil) {
        self.context = context
        self.lockGate = lockGate ?? HCShareExtensionLockGate(
            lockStateStore: KeychainAppLockStore.extensionStore(),
            credentialStore: KeychainStore.extensionStore(),
            snapshotLockStateProvider: { (try? HCSystemSnapshotStore.configured()?.read())?.appLock },
            authenticator: Self.deviceAuthenticator
        )
    }

    nonisolated private static func deviceAuthenticator(reason: String) async -> HCShareAuthOutcome {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            if let error = policyError,
               error.domain == LAErrorDomain,
               LAError.Code(rawValue: error.code) == .passcodeNotSet {
                return .unavailable
            }
            return .failed
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .succeeded(HCAuthContextBox(context)) : .failed
        } catch {
            let nsError = error as NSError
            if nsError.domain == LAErrorDomain, let code = LAError.Code(rawValue: nsError.code) {
                switch code {
                case .userCancel, .appCancel, .systemCancel:
                    return .cancelled
                case .passcodeNotSet:
                    return .unavailable
                default:
                    return .failed
                }
            }
            return .failed
        }
    }

    private func clearSensitiveDraftAndSession() {
        client = nil
        credentials = nil
        authenticatedContext = nil
        authorizedLockState = nil
        workspaces = []
        sessions = []
        workspace = ""
        session = ""
        text = ""
        images = []
        warning = nil
        createdSessionID = nil
    }

    func load() async {
        let current = generation
        loading = true
        error = nil
        isLocked = false
        defer { if generation == current { loading = false } }
        do {
            // 5.1: Enforce App Lock gate strictly BEFORE any network call or payload handling.
            let authResult = await lockGate.authorizeWithContext()
            let credentials: ServerCredentials
            switch authResult.outcome {
            case let .authorized(authorizedCredentials):
                credentials = authorizedCredentials
            case let .locked(message):
                guard generation == current, !Task.isCancelled else { return }
                clearSensitiveDraftAndSession()
                isLocked = true
                error = message
                return
            case let .notSignedIn(message):
                guard generation == current, !Task.isCancelled else { return }
                clearSensitiveDraftAndSession()
                error = message
                return
            }
            guard generation == current, !Task.isCancelled else { return }

            let url: URL
            switch ServerURLPolicy.resolveSavedSession(serverURL: credentials.serverURL) {
            case let .allowed(resolvedURL, _):
                url = resolvedURL
            case let .requiresMigration(_, message, _):
                throw ShareError.message(message)
            }
            self.credentials = credentials
            self.authenticatedContext = authResult.authenticationContext
            self.authorizedLockState = authResult.lockStateAtAuthorization
            let client = HappyClawAPIClient(baseURL: url, sessionToken: credentials.sessionToken)
            self.client = client
            var warnings: [String] = []
            var totalImagePayloadBytes = 0
            text = ""
            images = []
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
        guard let client, !target.isEmpty, !isLocked else { return }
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
        guard !sending, !isLocked, !workspace.isEmpty, let client, let expectedCredentials = credentials else { return }
        let current = generation; let target = workspace
        let cachedAuthContext = authenticatedContext
        let initialLockState = authorizedLockState
        // Re-verify App Lock and credential identity non-interactively before dispatching any mutating request.
        switch await lockGate.verifyBeforeSend(
            expectedCredentials: expectedCredentials,
            authenticationContext: cachedAuthContext,
            lockStateAtAuthorization: initialLockState
        ) {
        case .authorized:
            guard generation == current, !Task.isCancelled else { return }
            break
        case let .locked(message):
            guard generation == current, !Task.isCancelled else { return }
            clearSensitiveDraftAndSession()
            isLocked = true
            error = message
            return
        case let .notSignedIn(message):
            guard generation == current, !Task.isCancelled else { return }
            error = message
            return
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
                    guard try verifyCredentialConsistencyAfterStep(
                        expectedCredentials: expectedCredentials,
                        authenticationContext: cachedAuthContext,
                        lockStateAtAuthorization: initialLockState
                    ) else { return }
                    createdSessionID = created.id; id = created.id
                }
            } else { id = session }
            guard generation == current, !Task.isCancelled else { return }
            let verifyDispatchGate: @Sendable () async throws -> Void = { @MainActor [weak self] in
                guard let self, self.generation == current, !Task.isCancelled else {
                    throw CancellationError()
                }
                guard try self.verifyCredentialConsistencyAfterStep(
                    expectedCredentials: expectedCredentials,
                    authenticationContext: cachedAuthContext,
                    lockStateAtAuthorization: initialLockState
                ) else {
                    throw CancellationError()
                }
            }
            _ = try await client.sendMessage(
                workspaceJid: target,
                sessionId: id,
                content: text,
                attachments: images,
                clientMessageId: messageID,
                beforeAttachmentStep: verifyDispatchGate,
                beforeMessageDispatch: verifyDispatchGate
            )
            guard generation == current, !Task.isCancelled else { return }
            guard try verifyCredentialConsistencyAfterStep(
                expectedCredentials: expectedCredentials,
                authenticationContext: cachedAuthContext,
                lockStateAtAuthorization: initialLockState
            ) else { return }
            didFinishExtension = true
            context?.completeRequest(returningItems: nil)
        } catch {
            guard generation == current, !Task.isCancelled else { return }
            self.error = "发送失败：\(error.localizedDescription)"
        }
    }

    private func verifyCredentialConsistencyAfterStep(
        expectedCredentials: ServerCredentials,
        authenticationContext: HCAuthContextBox?,
        lockStateAtAuthorization: HCAppLockState?
    ) throws -> Bool {
        switch lockGate.verifyCredentialsNonInteractively(
            expectedCredentials: expectedCredentials,
            authenticationContext: authenticationContext,
            lockStateAtAuthorization: lockStateAtAuthorization
        ) {
        case .authorized:
            return true
        case let .locked(message):
            clearSensitiveDraftAndSession()
            isLocked = true
            error = message
            return false
        case .notSignedIn:
            throw ShareError.message("登录状态已改变，请重新分享。")
        }
    }

    func startLoad() {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.load()
        }
    }

    func startLoadSessions() {
        sessionsTask?.cancel()
        sessionsTask = Task { [weak self] in
            await self?.loadSessions()
        }
    }

    func startSend() {
        guard sendTask == nil, !sending else { return }
        let current = generation
        sendTask = Task { [weak self] in
            defer {
                if let self, self.generation == current {
                    self.sendTask = nil
                }
            }
            await self?.send()
        }
    }

    func cancel() {
        generation = UUID()
        loadTask?.cancel()
        loadTask = nil
        sessionsTask?.cancel()
        sessionsTask = nil
        sendTask?.cancel()
        sendTask = nil
        clearSensitiveDraftAndSession()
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
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { @Sendable url, error in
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
            Group {
                if model.isLocked {
                    VStack(spacing: 16) {
                        Image(systemName: "lock.shield.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(model.error ?? HCShareExtensionLockGate.unlockRequiredMessage)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text("分享内容未发送，也未在本地保存或排队。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重新验证") {
                            model.startLoad()
                        }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                        .disabled(model.loading)
                        Button("关闭") { model.cancel() }
                            .frame(minHeight: 44)
                    }
                    .padding(24)
                } else {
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
                        Button("发送到 HappyClaw") { model.startSend() }
                            .frame(minHeight: 44).accessibilityLabel("发送到 HappyClaw")
                            .disabled(model.loading || model.sending || model.workspace.isEmpty || (model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.images.isEmpty))
                        if model.sending { ProgressView("正在发送…") }
                    }
                }
            }
            .navigationTitle("分享到 HappyClaw")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { model.cancel() }.frame(minHeight: 44) } }
        }
        .task { model.startLoad() }
        .onChange(of: model.workspace) { _, _ in model.startLoadSessions() }
    }
}
