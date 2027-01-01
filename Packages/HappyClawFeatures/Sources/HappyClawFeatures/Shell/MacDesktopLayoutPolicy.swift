import Foundation
import HappyClawChatUI
import CoreGraphics
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Pure layout rules for the macOS desktop shell (#189). Kept platform-neutral so they are unit-tested
/// on every platform; only the macOS shell consumes the `isMac == true` branches.

/// Sidebar width: draggable between `min` and `max`, remembered across launches.
public enum HCMacSidebarWidthPolicy {
    public static let min: CGFloat = 240
    public static let max: CGFloat = 420
    public static let defaultWidth: CGFloat = 300
    public static let storageKey = "hc.mac.sidebarWidth"

    /// Clamps a measured or stored width; non-finite or non-positive values fall back to the default.
    public static func clamp(_ width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0 else { return defaultWidth }
        return Swift.min(Swift.max(width, min), max)
    }

    /// Whether a newly measured width is worth persisting (ignores sub-point jitter and collapsed columns).
    public static func shouldPersist(measured: CGFloat, stored: CGFloat) -> Bool {
        guard measured.isFinite, measured >= min - 1 else { return false }
        return abs(clamp(measured) - clamp(stored)) >= 1
    }
}

/// One centered reading column shared by the transcript and the composer across iPadOS and macOS.
public enum HCReadingColumnPolicy {
    public static let macMaxWidth: CGFloat = 760
    public static let defaultContentMaxWidth: CGFloat = 760
    /// Shared outer horizontal padding applied OUTSIDE the `760 pt` max-width net column so
    /// message bubbles, prose, background work dock, and composer align on exact leading/trailing edges.
    public static let regularHorizontalPadding: CGFloat = 24

    /// Whether the running build is the macOS desktop app.
    public static var isMacPlatform: Bool {
        #if canImport(AppKit)
        true
        #else
        false
        #endif
    }

    public static func contentMaxWidth(isMac: Bool) -> CGFloat {
        isMac ? macMaxWidth : defaultContentMaxWidth
    }

    public static func composerMaxWidth(isMac: Bool) -> CGFloat {
        isMac ? macMaxWidth : defaultContentMaxWidth
    }

    /// On macOS an empty session lifts the composer toward the vertical center of the column.
    public static func centersComposer(isMac: Bool, hasMessages: Bool, isLoading: Bool, isStreaming: Bool) -> Bool {
        isMac && !hasMessages && !isLoading && !isStreaming
    }

    /// Bottom lift that places a centered composer near the middle of `containerHeight`.
    public static func centeredComposerLift(containerHeight: CGFloat, composerHeight: CGFloat) -> CGFloat {
        guard containerHeight.isFinite, composerHeight.isFinite, containerHeight > composerHeight else { return 0 }
        return Swift.max(0, (containerHeight - composerHeight) / 2 - 40)
    }
}

/// Runtime probe detecting native modal sheets/covers/alerts presented outside `SceneSession`
/// (e.g. `rowAction` lightbox/file preview, QuickLook, file exporter, or system pickers),
/// scoped to the command's own window so sibling Stage Manager windows do not interfere.
@MainActor
enum HCSystemModalPresentationProbe {
    static func hasPresentedModal(in window: AnyObject?) -> Bool {
        #if canImport(UIKit)
        if let uiWindow = window as? UIWindow {
            return uiWindow.rootViewController?.presentedViewController != nil
        }
        // Only fall back to scanning UIApplication's foregroundActive scene when there is a single
        // window scene; in multi-window Stage Manager, an unbound compact scene must never read a
        // sibling window's modal presentation.
        let activeScenes = UIApplication.shared.connectedScenes.compactMap { scene -> UIWindowScene? in
            guard let windowScene = scene as? UIWindowScene,
                  windowScene.activationState == .foregroundActive else {
                return nil
            }
            return windowScene
        }
        guard activeScenes.count == 1,
              let keyWindow = activeScenes[0].windows.first(where: \.isKeyWindow) else {
            return false
        }
        return keyWindow.rootViewController?.presentedViewController != nil
        #elseif canImport(AppKit)
        guard let app = NSApp else { return false }
        if app.modalWindow != nil { return true }
        let targetWindow = (window as? NSWindow) ?? app.keyWindow
        if let targetWindow,
           targetWindow.attachedSheet != nil || !targetWindow.sheets.isEmpty {
            return true
        }
        return false
        #else
        return false
        #endif
    }
}

/// Esc stops the running turn only when nothing modal is on screen (a sheet, palette, search bar, or dialog owns Esc).
public enum HCEscapeStopPolicy {
    public struct ModalState: Equatable, Sendable {
        public var commandPalette = false
        public var quickSwitcher = false
        public var createWorkspace = false
        public var newSession = false
        public var workspaceFiles = false
        public var imBinding = false
        public var contextReset = false
        public var inbox = false
        public var workItemDetail = false
        public var settingsSheet = false
        public var backgroundTasksSheet = false
        public var presentedWebPage = false
        public var composerModal = false
        public var rowActionModal = false
        public var sidebarModal = false
        public var inChatSearch = false
        public var systemPresentedModal = false

        public init(
            commandPalette: Bool = false,
            quickSwitcher: Bool = false,
            createWorkspace: Bool = false,
            newSession: Bool = false,
            workspaceFiles: Bool = false,
            imBinding: Bool = false,
            contextReset: Bool = false,
            inbox: Bool = false,
            workItemDetail: Bool = false,
            settingsSheet: Bool = false,
            backgroundTasksSheet: Bool = false,
            presentedWebPage: Bool = false,
            composerModal: Bool = false,
            rowActionModal: Bool = false,
            sidebarModal: Bool = false,
            inChatSearch: Bool = false,
            systemPresentedModal: Bool = false
        ) {
            self.commandPalette = commandPalette
            self.quickSwitcher = quickSwitcher
            self.createWorkspace = createWorkspace
            self.newSession = newSession
            self.workspaceFiles = workspaceFiles
            self.imBinding = imBinding
            self.contextReset = contextReset
            self.inbox = inbox
            self.workItemDetail = workItemDetail
            self.settingsSheet = settingsSheet
            self.backgroundTasksSheet = backgroundTasksSheet
            self.presentedWebPage = presentedWebPage
            self.composerModal = composerModal
            self.rowActionModal = rowActionModal
            self.sidebarModal = sidebarModal
            self.inChatSearch = inChatSearch
            self.systemPresentedModal = systemPresentedModal
        }

        /// True when any modal sheet, dialog, popover, or pushed overlay other than the inline in-chat search bar is up.
        public var anyNonSearchModalPresented: Bool {
            commandPalette || quickSwitcher || createWorkspace || newSession
                || workspaceFiles || imBinding || contextReset || inbox || workItemDetail || settingsSheet
                || backgroundTasksSheet || presentedWebPage || composerModal || rowActionModal
                || sidebarModal || systemPresentedModal
        }

        public var anyPresented: Bool {
            anyNonSearchModalPresented || inChatSearch
        }
    }

    public static func shouldStop(isRunning: Bool, isStopping: Bool, modal: ModalState) -> Bool {
        isRunning && !isStopping && !modal.anyPresented
    }

    public enum EscapeAction: Equatable, Sendable {
        case dismissInChatSearch
        case stopRun
        case none
    }

    /// Resolves what a global `Esc` press should do without ever killing an active run while a modal or search bar is open.
    public static func resolveEscapeAction(
        isRunning: Bool,
        isStopping: Bool,
        modal: ModalState
    ) -> EscapeAction {
        guard !modal.anyNonSearchModalPresented else { return .none }
        if modal.inChatSearch { return .dismissInChatSearch }
        return (isRunning && !isStopping) ? .stopRun : .none
    }
}

/// Compact desktop rows keep the title on one line; the workspace name moves to the hover tooltip.
public enum HCSessionRowTagPolicy {
    public static func showsInlineWorkspaceTag(isCompactDesktop: Bool) -> Bool {
        !isCompactDesktop
    }
}

extension SceneSession {
    /// Everything on screen that owns the Esc key; Esc-to-stop stays off while any of it is up.
    var escapeModalState: HCEscapeStopPolicy.ModalState {
        HCEscapeStopPolicy.ModalState(
            commandPalette: commandPalettePresented,
            quickSwitcher: showQuickSwitcher,
            createWorkspace: showCreateWorkspace,
            newSession: newSessionWorkspaceJid != nil,
            workspaceFiles: showWorkspaceFilesSheet,
            imBinding: imBindingTarget != nil,
            contextReset: contextResetTarget != nil,
            inbox: chatInboxPresented,
            workItemDetail: presentedWorkItemDetailID != nil || !chatDetailPath.isEmpty,
            settingsSheet: settingsSheetPresented,
            backgroundTasksSheet: backgroundTasksSheet != nil,
            presentedWebPage: presentedWebPage != nil,
            composerModal: composerModalPresented,
            rowActionModal: rowActionModalPresented,
            sidebarModal: sidebarModalPresented || sidebarTransientState.hasActiveModal || sidebarSearchPresented,
            inChatSearch: hostsSharedInChatSearch && sidebarTransientState.inChatSearchVisible,
            systemPresentedModal: HCSystemModalPresentationProbe.hasPresentedModal(in: hostWindow)
        )
    }
}
