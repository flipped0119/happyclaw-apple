import Foundation
import HappyClawChatUI
import HappyClawCore
@testable import HappyClawFeatures
import SwiftUI
import Testing

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit

@MainActor
@Suite("FLP-496 macOS Composer & Native Sidebar")
struct FLP496MacComposerAndSidebarTests {
    @Test("HCComposerMacPasteDecision prioritizes images, collapses oversized text, and passes normal text")
    func macComposerPasteInterceptsImagesAndLargeTextBeforePlainText() {
        #expect(HCComposerMacPasteDecision.decide(hasImageContent: true, plainString: "short") == .imagePaste)
        let huge = String(repeating: "a", count: HCComposerPastePolicy.maxInlineUTF16 + 10)
        #expect(HCComposerMacPasteDecision.decide(hasImageContent: false, plainString: huge) == .largeText(huge))
        #expect(HCComposerMacPasteDecision.decide(hasImageContent: false, plainString: "hello") == .plainText)
        #expect(HCComposerMacPasteDecision.decide(hasImageContent: false, plainString: nil) == .plainText)
    }

    @Test("HCComposerMacKeyAction enforces IME pass-through, Enter/Shift+Enter, Cmd+Enter, and autocomplete navigation")
    func macComposerKeyActionHandlesReturnShiftReturnCmdReturnAndIME() {
        // Active IME composition always yields to AppKit.
        #expect(
            HCComposerMacKeyAction.resolve(
                keyCode: HCComposerMacKeyAction.returnKeyCode,
                modifiers: [],
                hasMarkedText: true,
                returnKeySendsMessage: true,
                canSend: true,
                isSending: false,
                completionNavigationActive: true,
                completionDismissActive: true,
                escapeCommandActive: true
            ) == .passThrough
        )

        // Plain Return sends when returnKeySendsMessage == true & canSend.
        #expect(
            HCComposerMacKeyAction.resolve(
                keyCode: HCComposerMacKeyAction.returnKeyCode,
                modifiers: [],
                hasMarkedText: false,
                returnKeySendsMessage: true,
                canSend: true,
                isSending: false,
                completionNavigationActive: false,
                completionDismissActive: false,
                escapeCommandActive: false
            ) == .applyCompletionOrSend
        )

        // Plain Return on empty draft when returnKeySendsMessage == true consumes without inserting newline.
        #expect(
            HCComposerMacKeyAction.resolve(
                keyCode: HCComposerMacKeyAction.returnKeyCode,
                modifiers: [],
                hasMarkedText: false,
                returnKeySendsMessage: true,
                canSend: false,
                isSending: false,
                completionNavigationActive: false,
                completionDismissActive: false,
                escapeCommandActive: false
            ) == .consumeNoOp
        )

        // Shift+Return and Option+Return insert literal newline.
        #expect(
            HCComposerMacKeyAction.resolve(
                keyCode: HCComposerMacKeyAction.returnKeyCode,
                modifiers: [.shift],
                hasMarkedText: false,
                returnKeySendsMessage: true,
                canSend: true,
                isSending: false,
                completionNavigationActive: false,
                completionDismissActive: false,
                escapeCommandActive: false
            ) == .insertNewline
        )
        #expect(
            HCComposerMacKeyAction.resolve(
                keyCode: HCComposerMacKeyAction.returnKeyCode,
                modifiers: [.option],
                hasMarkedText: false,
                returnKeySendsMessage: true,
                canSend: true,
                isSending: false,
                completionNavigationActive: false,
                completionDismissActive: false,
                escapeCommandActive: false
            ) == .insertNewline
        )

        // Cmd+Return and Cmd+Shift+Return route to command shortcuts.
        #expect(
            HCComposerMacKeyAction.resolve(
                keyCode: HCComposerMacKeyAction.returnKeyCode,
                modifiers: [.command],
                hasMarkedText: false,
                returnKeySendsMessage: false,
                canSend: true,
                isSending: false,
                completionNavigationActive: false,
                completionDismissActive: false,
                escapeCommandActive: false
            ) == .commandReturn
        )
        #expect(
            HCComposerMacKeyAction.resolve(
                keyCode: HCComposerMacKeyAction.returnKeyCode,
                modifiers: [.command, .shift],
                hasMarkedText: false,
                returnKeySendsMessage: false,
                canSend: true,
                isSending: false,
                completionNavigationActive: false,
                completionDismissActive: false,
                escapeCommandActive: false
            ) == .commandShiftReturn
        )

        // Arrow/Tab/Escape route when completion or escape command is active.
        #expect(
            HCComposerMacKeyAction.resolve(
                keyCode: HCComposerMacKeyAction.downArrowKeyCode,
                modifiers: [],
                hasMarkedText: false,
                returnKeySendsMessage: true,
                canSend: true,
                isSending: false,
                completionNavigationActive: true,
                completionDismissActive: true,
                escapeCommandActive: false
            ) == .moveCompletion(1)
        )
        #expect(
            HCComposerMacKeyAction.resolve(
                keyCode: HCComposerMacKeyAction.tabKeyCode,
                modifiers: [],
                hasMarkedText: false,
                returnKeySendsMessage: true,
                canSend: true,
                isSending: false,
                completionNavigationActive: true,
                completionDismissActive: true,
                escapeCommandActive: false
            ) == .tabCompletion
        )
        #expect(
            HCComposerMacKeyAction.resolve(
                keyCode: HCComposerMacKeyAction.escapeKeyCode,
                modifiers: [],
                hasMarkedText: false,
                returnKeySendsMessage: true,
                canSend: true,
                isSending: false,
                completionNavigationActive: false,
                completionDismissActive: false,
                escapeCommandActive: true
            ) == .escape
        )
    }

    @Test("HCComposerNSTextView intercepts large paste, commits marked IME text, and syncs caret selection")
    func macComposerNSTextViewLargePasteIMECommitAndCaretSelectionSync() {
        var boundText = ""
        var focused = true
        var largePastes: [String] = []
        var imagePasteCount = 0
        var selections: [HCComposerCaretSelection] = []

        let representable = HCComposerMacTextView(
            text: Binding(get: { boundText }, set: { boundText = $0 }),
            isFocused: Binding(get: { focused }, set: { focused = $0 }),
            placeholder: "输入消息",
            lineLimit: 6,
            minHeight: 48,
            trailingInset: 0,
            textColor: .primary,
            placeholderColor: .secondary,
            returnKeySendsMessage: true,
            canSend: true,
            isSending: false,
            completionNavigationActive: false,
            onApplyCompletion: { false },
            onTriggerSendDraft: {},
            onMoveCompletion: { _ in .ignored },
            onKeyboardShortcut: { _, _ in false },
            onLargePaste: { largePastes.append($0) },
            onImagePaste: {
                imagePasteCount += 1
                return true
            },
            onSelectionChange: { selections.append($0) }
        )

        let coordinator = representable.makeCoordinator()
        let scrollView = HCComposerMacScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 80))
        let textView = scrollView.composerTextView
        textView.delegate = coordinator
        textView.coordinator = coordinator

        // 1. Image-only pasteboard enables Edit -> Paste / pasteAsPlainText even with isRichText = false.
        #expect(HCComposerNSTextView.validatesPasteAction(isPasteSelector: true, isEditable: true, hasImageContent: true, superResult: false))
        #expect(!HCComposerNSTextView.validatesPasteAction(isPasteSelector: true, isEditable: false, hasImageContent: true, superResult: false))
        #expect(!HCComposerNSTextView.validatesPasteAction(isPasteSelector: true, isEditable: true, hasImageContent: false, superResult: false))
        #expect(HCComposerNSTextView.validatesPasteAction(isPasteSelector: false, isEditable: true, hasImageContent: true, superResult: true))

        // 2. Image paste interception.
        var plainFallbackCount = 0
        let imgDecision = textView.handlePaste(hasImageContent: true, plainString: "ignored") {
            plainFallbackCount += 1
        }
        #expect(imgDecision == .imagePaste)
        #expect(imagePasteCount == 1)
        #expect(plainFallbackCount == 0)

        // 2. Large text paste interception -> folded paste capsule callback.
        let huge = String(repeating: "line\n", count: 800)
        let textDecision = textView.handlePaste(hasImageContent: false, plainString: huge) {
            plainFallbackCount += 1
        }
        #expect(textDecision == .largeText(huge))
        #expect(largePastes == [huge])
        #expect(plainFallbackCount == 0)

        // 3. IME marked text commit synchronizes bound text and clears marked range.
        textView.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 0, length: 0))
        #expect(textView.hasMarkedText())
        coordinator.commitMarkedTextIfNeeded(textView)
        #expect(!textView.hasMarkedText())
        #expect(boundText == "nihao")

        // 4. Autocomplete trigger caret sync reports exact UTF-16 caret offset and range selection.
        textView.string = "hi /sk"
        textView.setSelectedRange(NSRange(location: 6, length: 0))
        coordinator.syncSelectionIfNeeded(textView)
        #expect(selections.last == .caret(utf16Offset: 6))

        textView.setSelectedRange(NSRange(location: 3, length: 3))
        coordinator.syncSelectionIfNeeded(textView)
        #expect(selections.last == .rangeSelection)
    }

    @Test("macOS sidebar uses native .listStyle(.sidebar) + .searchable without fake search box or HCTelegramSelectableRow")
    func macSidebarSearchPromptsAndNativeSidebarStructuralInvariants() throws {
        #expect(MacSidebarHeaderView.searchPrompt(for: .chat) == "搜索会话（⌘K 切换）")
        #expect(MacSidebarHeaderView.searchPrompt(for: .agents) == "搜索智能体")
        #expect(MacSidebarHeaderView.searchPrompt(for: .automations) == "搜索自动化与工作项")
        #expect(MacSidebarHeaderView.searchPrompt(for: .platform) == "搜索设置")

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/HappyClawFeatures")

        let macShell = try String(contentsOf: root.appendingPathComponent("Shell/MacTelegramShellView.swift"), encoding: .utf8)
        #expect(macShell.contains(".searchable("))
        #expect(macShell.contains("placement: .sidebar"))
        #expect(macShell.contains(".listStyle(.sidebar)"))
        #expect(!macShell.contains("HCTelegramSelectableRow"))

        let macHeader = try String(contentsOf: root.appendingPathComponent("Shell/MacSidebarHeaderView.swift"), encoding: .utf8)
        #expect(!macHeader.contains("TextField("))

        let macFeed = try String(contentsOf: root.appendingPathComponent("Shell/MacSessionFeedView.swift"), encoding: .utf8)
        #expect(macFeed.contains("List(selection: sessionSelection)"))
        #expect(macFeed.contains(".listStyle(.sidebar)"))

        let macDirectory = try String(contentsOf: root.appendingPathComponent("Shell/MacWorkspaceDirectoryComponents.swift"), encoding: .utf8)
        #expect(macDirectory.contains("List(selection: sessionSelection)"))
        #expect(macDirectory.contains(".listStyle(.sidebar)"))
        #expect(macDirectory.contains("MacSidebarWorkItemGroupRows"))
        #expect(!macDirectory.contains("SidebarWorkItemGroupContainerView"))

        let chatView = try String(contentsOf: root.appendingPathComponent("Features/Chat/ChatFeatureView.swift"), encoding: .utf8)
        #expect(chatView.contains("surfaceEngine == .table"))
        #expect(chatView.contains("tableViewport.focusPart(hitPart, ofMessage: messageId)"))

        let inputLeaf = try String(contentsOf: root.appendingPathComponent("Features/Chat/Composer/GlassChatComposer+InputLeaf.swift"), encoding: .utf8)
        #expect(inputLeaf.contains("HCComposerMacTextView("))
        #expect(inputLeaf.contains("onHardwareReturn:"))
        #expect(inputLeaf.contains("offersPageEditor"))
    }
}
#endif
