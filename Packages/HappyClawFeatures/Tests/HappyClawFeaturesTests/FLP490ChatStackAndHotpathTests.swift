import Foundation
import HappyClawChatUI
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import SwiftUI
import Testing

@Suite("FLP-490 chat stack, openURL hotpath, loading projection & search remap")
@MainActor
struct FLP490ChatStackAndHotpathTests {
    private func sampleMessage(id: String, content: String) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: "web:ws1",
            sender: "bot",
            senderName: "HappyClaw",
            content: content,
            timestamp: "2027-01-01T00:00:00Z",
            isFromMe: true
        )
    }

    @Test("List-level openURL routes workspace files, unmapped host paths, in-app web, system schemes, and refused URLs")
    func listLevelOpenURLRoutingCoversAllBranches() throws {
        var previewedPaths: [String] = []
        var toasts: [String] = []
        var presentedPages: [URL] = []

        let makeTarget: (String) -> WorkspaceReviewTarget? = { path in
            WorkspaceReviewTarget(generation: UUID(), workspaceJid: "web:ws1", sessionId: "s1", path: path)
        }

        // 1. Workspace file URL inside customCwd -> previews workspace file
        let workspaceFileURL = try #require(URL(string: "file:///repo/project/Sources/App.swift"))
        _ = ChatRowActionPresenter.resolveListOpenURL(
            workspaceFileURL,
            workspaceRoot: "/repo/project",
            resolveTarget: makeTarget,
            onPreviewFile: { previewedPaths.append($0.path) },
            onShowToast: { toasts.append($0) },
            onPresentWebPage: { presentedPages.append($0.url) }
        )
        #expect(previewedPaths == ["Sources/App.swift"])
        #expect(toasts.isEmpty)
        #expect(presentedPages.isEmpty)

        // 2. Host absolute file URL outside workspace -> shows unmapped toast
        let outsideFileURL = try #require(URL(string: "file:///etc/hosts"))
        _ = ChatRowActionPresenter.resolveListOpenURL(
            outsideFileURL,
            workspaceRoot: "/repo/project",
            resolveTarget: makeTarget,
            onPreviewFile: { previewedPaths.append($0.path) },
            onShowToast: { toasts.append($0) },
            onPresentWebPage: { presentedPages.append($0.url) }
        )
        #expect(previewedPaths == ["Sources/App.swift"])
        #expect(toasts.count == 1)

        // 3. HTTPS URL on iOS (with in-app presenter) -> opens in-app Safari sheet
        let webURL = try #require(URL(string: "https://example.com/docs"))
        _ = ChatRowActionPresenter.resolveListOpenURL(
            webURL,
            workspaceRoot: "/repo/project",
            resolveTarget: makeTarget,
            onPreviewFile: { previewedPaths.append($0.path) },
            onShowToast: { toasts.append($0) },
            onPresentWebPage: { presentedPages.append($0.url) }
        )
        #expect(presentedPages == [webURL])

        // 4. HTTPS URL on macOS (onPresentWebPage == nil) -> falls through to system action without toast
        let toastCountBeforeMac = toasts.count
        _ = ChatRowActionPresenter.resolveListOpenURL(
            webURL,
            workspaceRoot: "/repo/project",
            resolveTarget: makeTarget,
            onPreviewFile: { previewedPaths.append($0.path) },
            onShowToast: { toasts.append($0) },
            onPresentWebPage: nil
        )
        #expect(toasts.count == toastCountBeforeMac)

        // 5. Refused scheme -> shows security refusal toast
        let refusedURL = try #require(URL(string: "javascript:alert(1)"))
        _ = ChatRowActionPresenter.resolveListOpenURL(
            refusedURL,
            workspaceRoot: "/repo/project",
            resolveTarget: makeTarget,
            onPreviewFile: { previewedPaths.append($0.path) },
            onShowToast: { toasts.append($0) },
            onPresentWebPage: { presentedPages.append($0.url) }
        )
        #expect(toasts.count == toastCountBeforeMac + 1)
    }

    @Test("ChatRowActionHandler routes list-level openURL and preserves separate system openURL for external browser")
    func rowActionHandlerRoutesOpenURLAndSystemFallback() throws {
        let handler = ChatRowActionHandler()
        let url = try #require(URL(string: "https://example.com"))

        var intercepted: [URL] = []
        var openedOutside: [URL] = []
        handler.onOpenURL = { incoming in
            intercepted.append(incoming)
            return .handled
        }
        handler.openSystemURL = { incoming in
            openedOutside.append(incoming)
        }

        _ = handler.handleOpenURL(url)
        handler.openSystemURL?(url)

        #expect(intercepted == [url])
        #expect(openedOutside == [url])
    }

    @Test("ChatSessionLoadingObserver projects loading state strictly for the active session key")
    func sessionLoadingObserverProjectsOnlyActiveSessionKey() {
        let backgroundLoads: Set<String> = ["web:ws1#bg-1", "web:ws2#bg-2"]
        #expect(!ChatSessionLoadingObserver.isActiveSessionLoading(
            activeSessionKey: nil,
            loadingMessageKeys: backgroundLoads
        ))
        #expect(!ChatSessionLoadingObserver.isActiveSessionLoading(
            activeSessionKey: "web:ws1#active",
            loadingMessageKeys: backgroundLoads
        ))
        #expect(ChatSessionLoadingObserver.isActiveSessionLoading(
            activeSessionKey: "web:ws1#bg-1",
            loadingMessageKeys: backgroundLoads
        ))
    }

    @Test("ChatSessionLoadingProjection resolves initial/switched loading synchronously without steady-state global reads")
    func sessionLoadingProjectionLifecyclePreventsInitialBounceAndSteadyStateReads() {
        let loadingKeys: Set<String> = ["web:ws1#loading-a", "web:ws1#loading-b"]
        var fallbackCalls: [String] = []

        // 1. Initial mount before observer syncs: falls back synchronously so openingPhase starts in `.loading`
        //    instead of bouncing `.content -> .loading -> .content`.
        let unprojected = ChatSessionLoadingProjection()
        let initialIsLoading = ChatSessionLoadingProjection.resolve(
            projected: unprojected,
            activeSessionKey: "web:ws1#loading-a"
        ) { key in
            fallbackCalls.append(key)
            return loadingKeys.contains(key)
        }
        #expect(initialIsLoading == true)
        #expect(fallbackCalls == ["web:ws1#loading-a"])
        #expect(ChatOpeningPhase.resolve(isLoading: initialIsLoading, hasMessages: false) == .loading)

        // 2. Steady state after observer syncs for active session: NEVER invokes fallback (no global subscription).
        let synced = ChatSessionLoadingProjection(sessionKey: "web:ws1#loading-a", isLoading: true)
        let steadyIsLoading = ChatSessionLoadingProjection.resolve(
            projected: synced,
            activeSessionKey: "web:ws1#loading-a"
        ) { key in
            fallbackCalls.append(key)
            return false
        }
        #expect(steadyIsLoading == true)
        #expect(fallbackCalls == ["web:ws1#loading-a"])

        // 3. Synchronous switch to a different already-loading session: falls back for the new key immediately.
        let switchedIsLoading = ChatSessionLoadingProjection.resolve(
            projected: synced,
            activeSessionKey: "web:ws1#loading-b"
        ) { key in
            fallbackCalls.append(key)
            return loadingKeys.contains(key)
        }
        #expect(switchedIsLoading == true)
        #expect(fallbackCalls == ["web:ws1#loading-a", "web:ws1#loading-b"])

        // 4. Nil active session always resolves false without fallback.
        #expect(!ChatSessionLoadingProjection.resolve(
            projected: synced,
            activeSessionKey: nil
        ) { key in
            fallbackCalls.append(key)
            return true
        })
        #expect(fallbackCalls == ["web:ws1#loading-a", "web:ws1#loading-b"])
    }

    @Test("In-chat search remaps active index by messageId when older matching history is prepended")
    func inChatSearchRemapsActiveIndexByMessageIdAfterOlderHistoryPrepend() {
        let initialMessages = [
            sampleMessage(id: "m5", content: "Alpha match one"),
            sampleMessage(id: "m6", content: "Unrelated text"),
            sampleMessage(id: "m9", content: "alpha match two"),
        ]
        let initialMatches = ChatInChatSearchMatchPolicy.matchingMessageIds(in: initialMessages, query: "  ALPHA ")
        #expect(initialMatches == ["m5", "m9"])
        #expect(ChatInChatSearchMatchPolicy.matchingMessageIds(in: initialMessages, query: "   ").isEmpty)

        // Older history prepends two new matches before "m5".
        let afterPrepend = [
            sampleMessage(id: "m1", content: "Older alpha hit"),
            sampleMessage(id: "m3", content: "Another alpha hit"),
        ] + initialMessages
        let updatedMatches = ChatInChatSearchMatchPolicy.matchingMessageIds(in: afterPrepend, query: "alpha")
        #expect(updatedMatches == ["m1", "m3", "m5", "m9"])

        // Previously focused at index 0 ("m5") -> must remap to index 2 ("m5").
        let remapped = ChatInChatSearchMatchPolicy.remappedIndex(
            activeMessageId: "m5",
            previousIndex: 0,
            in: updatedMatches
        )
        #expect(remapped == 2)
        #expect(updatedMatches[remapped] == "m5")

        // Deleted previously active message -> safely clamps previousIndex into valid range.
        let afterDelete = ["m1", "m3"]
        #expect(ChatInChatSearchMatchPolicy.remappedIndex(
            activeMessageId: "m5",
            previousIndex: 5,
            in: afterDelete
        ) == 1)

        // Empty updated list -> resets to 0.
        #expect(ChatInChatSearchMatchPolicy.remappedIndex(
            activeMessageId: "m5",
            previousIndex: 2,
            in: []
        ) == 0)
    }
}
