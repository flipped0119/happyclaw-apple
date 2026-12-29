import Foundation
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawKit

#if canImport(UIKit)
import UIKit
#endif

/// Immutable checkout and identity captured when opening a preview/review.
public struct WorkspaceReviewTarget: Identifiable, Sendable, Equatable {
    public var id: String {
        if let attachmentRef {
            return "\(generation)/\(userEpoch)/\(workspaceJid)/\(sessionId ?? "")/ref:\(attachmentRef)"
        }
        return "\(generation)/\(userEpoch)/\(workspaceJid)/\(sessionId ?? "")/path:\(path)"
    }
    public let generation: UUID
    public let userEpoch: UInt64
    public let workspaceJid: String
    public let sessionId: String?
    public let path: String
    /// Optional human-readable filename (e.g. `MessageAttachment.name`) used when `path` is opaque or lacks an extension.
    public let displayName: String?
    public let attachmentRef: String?

    public init(
        generation: UUID,
        workspaceJid: String,
        sessionId: String?,
        path: String,
        displayName: String? = nil,
        attachmentRef: String? = nil,
        userEpoch: UInt64 = 0
    ) {
        self.generation = generation
        self.userEpoch = userEpoch
        self.workspaceJid = workspaceJid
        self.sessionId = sessionId
        self.path = path
        self.attachmentRef = attachmentRef
        let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// Display title shown in navigation bars and cards.
    public var title: String {
        if let displayName { return displayName }
        let component = (path as NSString).lastPathComponent
        return component.isEmpty ? "文件" : component
    }

    /// Best path/filename string for `WorkspaceFileKind.classify` and extension badges.
    public var classificationPath: String {
        if WorkspaceFileKind.classify(path) != .other { return path }
        if let displayName, WorkspaceFileKind.classify(displayName) != .other { return displayName }
        if !(path as NSString).pathExtension.isEmpty { return path }
        if let displayName, !(displayName as NSString).pathExtension.isEmpty { return displayName }
        return path
    }

    /// Safe filename used when writing the downloaded copy to disk (preserves `displayName` extension for QuickLook/Share).
    public var downloadFileName: String {
        let pathLeaf = (path as NSString).lastPathComponent
        if let displayName {
            let safeDisplay = (displayName as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            let isSafe = !safeDisplay.isEmpty
                && safeDisplay != "."
                && safeDisplay != ".."
                && safeDisplay != "/"
                && !safeDisplay.contains("/")
                && !safeDisplay.contains("\\")
                && !safeDisplay.contains("\0")
                && !safeDisplay.contains("\r")
                && !safeDisplay.contains("\n")
            if isSafe,
               !(safeDisplay as NSString).pathExtension.isEmpty || (pathLeaf as NSString).pathExtension.isEmpty {
                return safeDisplay
            }
        }
        return (pathLeaf.isEmpty || pathLeaf == "/" || pathLeaf == "." || pathLeaf == "..") ? "file" : pathLeaf
    }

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
        fallbackSessionId: String?,
        userEpoch: UInt64 = 0
    ) -> WorkspaceReviewTarget? {
        guard attachment.isFile,
              let rawPath = attachment.ref ?? attachment.path,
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
            path: normalizedPath,
            displayName: attachment.name,
            attachmentRef: attachment.ref,
            userEpoch: userEpoch
        )
    }
}

/// Streams a locally downloaded file URL to SwiftUI's `.fileExporter` without loading large payloads into memory.
public struct HCExportableFile: Transferable, Sendable, Equatable {
    public let url: URL
    public let filename: String

    public init(url: URL, filename: String? = nil) {
        self.url = url
        let candidate = filename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = (candidate?.isEmpty == false ? candidate : nil) ?? url.lastPathComponent
        self.filename = resolved.isEmpty ? "file" : resolved
    }

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { item in
            SentTransferredFile(item.url)
        }
    }
}

public enum HCFileExportError {
    /// Returns `true` when `.fileExporter` reported user cancellation rather than a real I/O failure.
    public static func isUserCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError
    }
}

/// Non-observable weak window holder so `UIViewRepresentable` never mutates SwiftUI `@State` during
/// `updateUIView` and never strongly retains a `UIWindow` across multi-window scene closes.
@MainActor
public final class HCWindowBox {
    #if canImport(UIKit)
    public weak var window: UIWindow?
    #endif

    public init() {}
}

/// Presents the native system share sheet on UIKit platforms (includes "Save to Files", AirDrop, etc.).
/// Never silently drops a presentation during an active modal/context-menu transition, and pins
/// presentation to the caller's own `UIWindow` on multi-window iPadOS.
@MainActor
public enum HCSystemFileShare {
    public enum PresentationResult: Equatable, Sendable {
        case presented
        case busyTransitioning
        case unavailable
    }

    #if canImport(UIKit)
    public static func isTransitionBusy(in hostWindow: UIWindow?) -> Bool {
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

    /// Returns `true` if another sheet/modal/alert (not actively dismissing) is already presented over this window.
    public static func hasActiveModalPresentation(in hostWindow: UIWindow?) -> Bool {
        guard let root = resolvedWindow(hostWindow)?.rootViewController else { return false }
        var top = root
        while let next = top.presentedViewController {
            if !next.isBeingDismissed { return true }
            top = next
        }
        return false
    }

    public static func presentIfAvailable(url: URL, in hostWindow: UIWindow?) -> PresentationResult {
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

        guard let sourceView = top.viewIfLoaded, sourceView.window != nil else {
            return .unavailable
        }

        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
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
        // Always prefer the caller's window anchor (from `HCUIWindowProbe`) so multi-window
        // iPadOS / Stage Manager presentations never cross scenes.
        if let hostWindow { return hostWindow }
        // Narrowed fallback when no window anchor is available: restrict strictly to active
        // foreground scenes' normal, visible windows rather than arbitrary connected scenes.
        let activeScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        return activeScenes
            .compactMap { scene in
                scene.windows.first(where: { $0.isKeyWindow && !$0.isHidden && $0.windowLevel == .normal })
                    ?? scene.windows.first(where: { !$0.isHidden && $0.windowLevel == .normal })
            }
            .first
    }
    #else
    public static func isTransitionBusy() -> Bool { false }
    public static func hasActiveModalPresentation() -> Bool { false }
    public static func presentIfAvailable(url: URL) -> PresentationResult { .unavailable }
    #endif
}

#if canImport(UIKit)
/// Zero-sized background probe that writes the hosting `UIWindow` into a non-observable weak box.
public struct HCUIWindowProbe: UIViewRepresentable {
    public let box: HCWindowBox

    public init(box: HCWindowBox) {
        self.box = box
    }

    public func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.box = box
        return view
    }

    public func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.box = box
        box.window = uiView.window
    }

    public final class ProbeView: UIView {
        public weak var box: HCWindowBox?
        public override func didMoveToWindow() {
            super.didMoveToWindow()
            box?.window = window
        }
    }
}
#endif
