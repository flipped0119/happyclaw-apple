import Foundation
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawKit

#if canImport(UIKit)
import UIKit
#endif

extension WorkspaceReviewTarget {
    /// Builds a `WorkspaceReviewTarget` for a `send_file` attachment.
    /// - The attachment's own `agentId` takes precedence over the parsed/active session ID so switching
    ///   sessions or inspecting worktree messages never resolves against the wrong checkout.
    /// - `fallbackSessionId` is only used when the message belongs to the same workspace as the fallback,
    ///   preventing cross-workspace workspace-level messages from borrowing an unrelated worktree ID.
    public static func forFileAttachment(
        _ attachment: MessageAttachment,
        chatJid: String,
        generation: UUID,
        fallbackWorkspaceJid: String?,
        fallbackSessionId: String?
    ) -> WorkspaceReviewTarget? {
        guard attachment.isFile,
              let rawPath = attachment.path,
              let normalizedPath = WorkspaceFilePreviewLogic.relativeAttachmentPath(rawPath) else {
            return nil
        }

        let (parsedWorkspace, parsedSession) = SessionAddress.split(chatJid)
        let workspaceJid: String? = {
            if !parsedWorkspace.isEmpty { return parsedWorkspace }
            if let fallbackWorkspaceJid, !fallbackWorkspaceJid.isEmpty { return fallbackWorkspaceJid }
            return nil
        }()
        guard let workspaceJid else { return nil }

        let explicitAgent = attachment.agentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sameWorkspaceAsFallback = parsedWorkspace.isEmpty || parsedWorkspace == fallbackWorkspaceJid
        let resolvedSessionId: String? = {
            if let explicitAgent, !explicitAgent.isEmpty { return explicitAgent }
            if let parsedSession, !parsedSession.isEmpty { return parsedSession }
            if sameWorkspaceAsFallback, let fallbackSessionId, !fallbackSessionId.isEmpty { return fallbackSessionId }
            return nil
        }()

        return WorkspaceReviewTarget(
            generation: generation,
            workspaceJid: workspaceJid,
            sessionId: resolvedSessionId,
            path: normalizedPath
        )
    }
}

/// Streams a locally downloaded file URL to SwiftUI's `.fileExporter` without loading large payloads into memory.
struct HCExportableFile: Transferable, Sendable, Equatable {
    let url: URL
    let filename: String

    init(url: URL, filename: String? = nil) {
        self.url = url
        let candidate = filename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = (candidate?.isEmpty == false ? candidate : nil) ?? url.lastPathComponent
        self.filename = resolved.isEmpty ? "file" : resolved
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { item in
            SentTransferredFile(item.url)
        }
    }
}

/// Presents the native system share sheet on UIKit platforms (includes "Save to Files", AirDrop, etc.).
/// Never silently drops a presentation during an active modal/context-menu transition, and pins
/// presentation to the caller's own `UIWindow` on multi-window iPadOS.
@MainActor
enum HCSystemFileShare {
    enum PresentationResult: Equatable {
        case presented
        case busyTransitioning
        case unavailable
    }

    #if canImport(UIKit)
    static func isTransitionBusy(in hostWindow: UIWindow?) -> Bool {
        guard let root = resolvedWindow(hostWindow)?.rootViewController else { return false }
        var top = root
        while let next = top.presentedViewController {
            if next.isBeingDismissed || next.isBeingPresented || next.transitionCoordinator != nil {
                return true
            }
            top = next
        }
        return top.isBeingDismissed || top.isBeingPresented || top.transitionCoordinator != nil
    }

    static func presentIfAvailable(url: URL, in hostWindow: UIWindow?) -> PresentationResult {
        guard let root = resolvedWindow(hostWindow)?.rootViewController else { return .unavailable }
        var top = root
        while let next = top.presentedViewController {
            if next.isBeingDismissed || next.isBeingPresented || next.transitionCoordinator != nil {
                return .busyTransitioning
            }
            top = next
        }
        if top.presentedViewController != nil
            || top.isBeingDismissed
            || top.isBeingPresented
            || top.transitionCoordinator != nil {
            return .busyTransitioning
        }

        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController, let sourceView = top.view {
            popover.sourceView = sourceView
            popover.sourceRect = CGRect(
                x: sourceView.bounds.midX,
                y: sourceView.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        top.present(controller, animated: true)
        return .presented
    }

    private static func resolvedWindow(_ hostWindow: UIWindow?) -> UIWindow? {
        if let hostWindow { return hostWindow }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let preferredScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        return preferredScene?.windows.first(where: \.isKeyWindow) ?? preferredScene?.windows.first
    }
    #else
    static func isTransitionBusy() -> Bool { false }

    static func presentIfAvailable(url: URL) -> PresentationResult { .unavailable }
    #endif
}

#if canImport(UIKit)
/// Zero-sized background probe that captures the hosting `UIWindow` for multi-window iPadOS presentation.
struct HCUIWindowProbe: UIViewRepresentable {
    let onWindow: @MainActor (UIWindow?) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.onWindow = onWindow
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onWindow = onWindow
        onWindow(uiView.window)
    }

    final class ProbeView: UIView {
        var onWindow: (@MainActor (UIWindow?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindow?(window)
        }
    }
}
#endif
