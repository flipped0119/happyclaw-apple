import Foundation
import Observation
import Testing
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

@MainActor
@Suite("Composer Alma UX regressions: observation isolation, paste expand, mid-draft autocomplete, post-send continuity")
struct ComposerAlmaUXRegressionTests {
    private let transport = StubHTTPTransport()

    private struct Harness {
        let env: AppEnvironment
        let store: AppStore
        let scene: SceneSession
        let defaults: UserDefaults
        let suite: String
        let rootDir: URL
    }

    private func withHarness(
        selectSession: Bool = true,
        _ body: @MainActor (Harness) async throws -> Void
    ) async throws {
        let suite = "io.happyclaw.composer.alma.ux.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-composer-alma-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let url = try #require(URL(string: "https://composer.example.com"))
        let creds = ServerCredentials(serverURL: url.absoluteString, username: "alice", sessionToken: "tok.sig")
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(creds),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: rootDir,
            outboxRetryDelays: [],
            isNetworkSatisfied: { true },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: url.absoluteString,
            username: creds.username
        )
        let store = session.store
        store.serverURLString = url.absoluteString
        store.activateIdentity(serverURL: url.absoluteString, username: creds.username)
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
        store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: creds.sessionToken)
        store.connectionState = .connected(demo: false)
        store.workspaces = [WorkspaceGroup(jid: "web:ios", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:ios"] = [
            SessionInfo(id: "s1", name: "主对话", status: "idle", createdAt: "2026-12-27T01:00:00Z"),
        ]
        let scene = env.makeSceneSession()
        if selectSession {
            await scene.selectSession(workspaceJid: "web:ios", sessionId: "s1", loadContent: false)
        }
        defer {
            store.cancelAllOutboxTasks()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: rootDir)
        }
        try await body(Harness(env: env, store: store, scene: scene, defaults: defaults, suite: suite, rootDir: rootDir))
    }

    private func invalidates(_ read: () -> Void, by mutate: () -> Void) -> Bool {
        let fired = ObservationFlag()
        withObservationTracking(read) { fired.set() }
        mutate()
        return fired.value
    }

    @Test("60Hz audioLevel and 1Hz elapsedSeconds updates never invalidate non-status composer observations")
    func voiceAudioLevelAndElapsedDoNotInvalidateUnrelatedComposerReads() async throws {
        try await withHarness { h in
            let dictation = h.scene.voiceDictation
            dictation.state = .recording
            h.scene.composerText = "草稿内容"
            h.scene.addPastedTextBlock("折叠长日志")

            // High-frequency audioLevel ticks must NOT invalidate composer draft, attachments,
            // pasted blocks, errorMessage, or dictation.state (read by GlassChatComposer).
            #expect(!invalidates({
                _ = h.scene.composerText
                _ = h.scene.composerAttachments
                _ = h.scene.composerPastedBlocks
                _ = dictation.state
                _ = dictation.errorMessage
                _ = dictation.activeEngineBadge
            }, by: {
                dictation.audioLevel = 0.42
                dictation.audioLevel = 0.87
                dictation.elapsedSeconds = 12
            }))

            // The dedicated ComposerVoiceStatusBar leaf DOES observe audioLevel and elapsedSeconds.
            #expect(invalidates({ _ = dictation.audioLevel }, by: { dictation.audioLevel = 0.65 }))
            #expect(invalidates({ _ = dictation.elapsedSeconds }, by: { dictation.elapsedSeconds = 13 }))
            #expect(invalidates({ _ = dictation.state }, by: { dictation.state = .idle }))
        }
    }

    @Test("Expanding a collapsed pasted block writes back into composerText, removes the chip, and persists draft")
    func expandPastedTextBlockRestoresInlineDraftAndRemovesChip() async throws {
        try await withHarness { h in
            let key = try #require(h.scene.activeSessionKey)
            let first = HCPastedTextBlock(text: "  func logLine() {\n      print(\"ok\")\n  }")
            let second = HCPastedTextBlock(text: "second stack trace")
            h.scene.composerPastedBlocks = [first, second]

            // 1. Expand into empty composer: preserves leading indentation verbatim and removes only the expanded chip.
            #expect(h.scene.expandPastedTextBlockToComposer(id: first.id))
            #expect(h.scene.composerText == first.text)
            #expect(h.scene.composerPastedBlocks == [second])
            #expect(h.store.draftsBySessionKey[h.store.draftKey(key)]?.text == first.text)

            // 2. Expand second block onto non-empty composer: separates with a blank line.
            #expect(h.scene.expandPastedTextBlockToComposer(id: second.id))
            #expect(h.scene.composerText == "\(first.text)\n\n\(second.text)")
            #expect(h.scene.composerPastedBlocks.isEmpty)

            // 3. Unknown block ID returns false and leaves composer unchanged.
            #expect(!h.scene.expandPastedTextBlockToComposer(id: UUID()))
            #expect(h.scene.composerText == "\(first.text)\n\n\(second.text)")
        }
    }

    @Test("Expanding an unkeyed pasted block before session selection works cleanly")
    func expandUnkeyedPastedBlockBeforeSessionSelection() async throws {
        try await withHarness(selectSession: false) { h in
            let chip = HCPastedTextBlock(text: "unkeyed log output")
            h.scene.composerText = "请排查"
            h.scene.composerPastedBlocks = [chip]

            #expect(h.scene.expandPastedTextBlockToComposer(id: chip.id))
            #expect(h.scene.composerText == "请排查\n\nunkeyed log output")
            #expect(h.scene.composerPastedBlocks.isEmpty)
        }
    }

    @Test("Mid-draft caret triggers autocomplete for both @file and /skill and replaces in place")
    func midDraftAutocompleteDetectionChoicesAndInPlaceReplacement() async throws {
        try await withHarness { h in
            let key = try #require(h.scene.activeSessionKey)
            h.store.skills = [
                SkillItem(id: "rev", name: "review-pr", description: "审查改动", enabled: true),
            ]
            h.store.sharedData.autocompleteRootFilesBySessionKey[key] = [
                WorkspaceFileEntry(name: "README.md", path: "docs/README.md", type: "file"),
                WorkspaceFileEntry(name: "Composer.swift", path: "Sources/Composer.swift", type: "file"),
            ]

            // 1. Mid-draft @file detection & replacement with caret placed at end of inserted mention.
            let fileDraft = "请检查 @read 然后总结"
            let fileCursorOffset = "请检查 @read".utf16.count
            h.scene.composerText = fileDraft
            let fileTrigger = try #require(
                ComposerAutocompleteTrigger.detect(in: fileDraft, utf16Offset: fileCursorOffset)
            )
            #expect(fileTrigger.query == "read")
            let fileChoices = ComposerAutocompleteOverlay.choices(trigger: fileTrigger, store: h.store, scene: h.scene)
            let readmeChoice = try #require(fileChoices.first { $0.id == "docs/README.md" })
            let appliedFile = try #require(
                ComposerAutocompleteTrigger.applying(
                    replacement: readmeChoice.replacement,
                    to: fileDraft,
                    range: fileTrigger.range
                )
            )
            #expect(appliedFile.text == "请检查 @\"docs/README.md\" 然后总结")
            let fileCaretIndex = HCComposerAutocompleteTrigger.cursorIndex(
                in: appliedFile.text,
                utf16Offset: appliedFile.cursorUTF16Offset
            )
            #expect(String(appliedFile.text[..<fileCaretIndex]) == "请检查 @\"docs/README.md\" ")

            // 2. Mid-draft /skill detection & replacement.
            let skillDraft = "帮我 /rev 这个分支"
            let skillCursorOffset = "帮我 /rev".utf16.count
            h.scene.composerText = skillDraft
            let skillTrigger = try #require(
                ComposerAutocompleteTrigger.detect(in: skillDraft, utf16Offset: skillCursorOffset)
            )
            #expect(skillTrigger.query == "rev")
            let skillChoices = ComposerAutocompleteOverlay.choices(trigger: skillTrigger, store: h.store, scene: h.scene)
            let reviewChoice = try #require(skillChoices.first { $0.id == "skill:rev" })
            let appliedSkill = try #require(
                ComposerAutocompleteTrigger.applying(
                    replacement: reviewChoice.replacement,
                    to: skillDraft,
                    range: skillTrigger.range
                )
            )
            #expect(appliedSkill.text == "帮我 /review-pr 这个分支")
            let skillCaretIndex = HCComposerAutocompleteTrigger.cursorIndex(
                in: appliedSkill.text,
                utf16Offset: appliedSkill.cursorUTF16Offset
            )
            #expect(String(appliedSkill.text[..<skillCaretIndex]) == "帮我 /review-pr ")

            // 3. Cursor-aware dismissedKey keeps dismissal only while cursor remains on same token.
            let dismissed = skillTrigger.dismissKey
            #expect(
                ComposerAutocompletePolicy.dismissedKey(
                    afterTextChange: skillDraft,
                    cursorUTF16Offset: skillCursorOffset,
                    current: dismissed
                ) == dismissed
            )
            #expect(
                ComposerAutocompletePolicy.dismissedKey(
                    afterTextChange: skillDraft,
                    cursorUTF16Offset: skillDraft.utf16.count,
                    current: dismissed
                ) == nil
            )
        }
    }

    @Test("Post-send draft clear preserves card presentation stability while phone keyboard stays up")
    func postSendDraftClearMaintainsCardContinuity() async throws {
        try await withHarness { h in
            transport.handler = { req in
                StubHTTPTransport.response(
                    for: req,
                    status: 200,
                    body: #"{"success":true,"message_id":"srv-alma-1","disposition":"started"}"#
                )
            }

            h.scene.composerText = "连续追问第一条"
            let shouldHold = HCComposerPostSendHoldPolicy.shouldHoldCardOnSend(
                isDesktop: false,
                isKeyboardActive: true,
                isComposerFocused: true
            )
            #expect(shouldHold)

            #expect(await h.scene.sendCurrentDraft())
            #expect(h.scene.composerText.isEmpty)

            // Even if focus transiently dips to false on the send-clear frame, card stays open without flashing capsule.
            #expect(
                HCComposerPresentation.resolve(
                    isDesktop: false,
                    focused: false,
                    hasDraft: false,
                    hasAttachments: false,
                    hasQueuedItems: false,
                    holdingCardAfterSend: shouldHold
                ) == .card
            )
            // Once hold expires and keyboard is dismissed, it cleanly rests back as capsule.
            #expect(
                HCComposerPresentation.resolve(
                    isDesktop: false,
                    focused: false,
                    hasDraft: false,
                    hasAttachments: false,
                    hasQueuedItems: false,
                    holdingCardAfterSend: false
                ) == .capsule
            )
        }
    }

    @Test("Expanding a pasted block is rejected while a draft submission is in flight")
    func expandPastedBlockBlockedDuringSubmission() async throws {
        try await withHarness { h in
            h.scene.composerText = "前言"
            h.scene.addPastedTextBlock("line 1\nline 2\nline 3\nline 4\nline 5")
            let block = try #require(h.scene.composerPastedBlocks.first)
            let token = try #require(h.scene.beginDraftSubmission())
            defer { h.scene.endDraftSubmission(token) }

            #expect(!h.scene.expandPastedTextBlockToComposer(id: block.id))
            #expect(h.scene.composerPastedBlocks.count == 1)
            #expect(h.scene.composerText == "前言")
        }
    }
}
