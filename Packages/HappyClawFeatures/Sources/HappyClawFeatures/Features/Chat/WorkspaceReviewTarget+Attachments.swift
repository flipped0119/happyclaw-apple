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
    /// The attachment's own `agentId` takes precedence over the parsed/active session ID so switching
    /// sessions or inspecting worktree messages never resolves against the wrong checkout.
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
        let resolvedSessionId: String? = {
            if let explicitAgent, !explicitAgent.isEmpty { return explicitAgent }
            if let parsedSession, !parsedSession.isEmpty { return parsedSession }
            if let fallbackSessionId, !fallbackSessionId.isEmpty { return fallbackSessionId }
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

/// Presents the native system share sheet on UIKit platforms (includes "Save to Files", AirDrop, etc.)
/// and returns `false` on AppKit or when no presenter is available so callers fall back to `.fileExporter`.
@MainActor
enum HCSystemFileShare {
    @discardableResult
    static func presentIfAvailable(url: URL) -> Bool {
        #if canImport(UIKit)
        guard let presenter = activeTopmostViewController() else { return false }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController, let sourceView = presenter.view {
            popover.sourceView = sourceView
            popover.sourceRect = CGRect(
                x: sourceView.bounds.midX,
                y: sourceView.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        presenter.present(controller, animated: true)
        return true
        #else
        return false
        #endif
    }

    #if canImport(UIKit)
    private static func activeTopmostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let preferredScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow = preferredScene?.windows.first(where: \.isKeyWindow) ?? preferredScene?.windows.first
        guard var top = keyWindow?.rootViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }
    #endif
}
