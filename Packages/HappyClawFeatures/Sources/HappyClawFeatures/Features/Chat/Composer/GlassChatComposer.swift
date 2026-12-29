import PhotosUI
import HappyClawChatUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif


// MARK: - Floating Liquid Glass Composer Dock

struct GlassChatComposer: View {
    @Environment(AppStore.self) var store
    @Environment(SceneSession.self) var scene
    @Environment(\.hcPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    @Environment(\.hcIsSectionActive) private var isSectionActive
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    #endif
    var isComposerFocused: Binding<Bool>
    var isKeyboardActive: Bool

    @Namespace var composerActionNS
    @State var autocompleteSelection = 0
    @State var dismissedAutocompleteKey: String?
    @State var composerCaretSelection: HCComposerCaretSelection = .endOfText
    #if !canImport(UIKit)
    @FocusState private var textFieldFocused: Bool
    @State var macCaretRestoreGeneration: UInt64 = 0
    #endif
    @State var showModelPicker = false
    @State var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State var showFileImporter = false
    // RFC-0003 P0-1: run state derives from the reducer and changes every streaming flush;
    // a leaf observer republishes it so the composer body re-renders only on transitions.
    @State private var runState = ComposerRunState()
    /// Holds `.card` presentation briefly after sending on phone so transient focus jitter
    /// during draft clear never flashes Capsule → Card.
    @State var holdCardAfterSend = false
    @State var postSendHoldGeneration: UInt64 = 0
    @State var postSendHoldTask: Task<Void, Never>?
    @State var liveKeyboardActive = false
    @State var composerSelectionResetGeneration: UInt64 = 0
    var voiceDictation: ComposerVoiceDictation { scene.voiceDictation }
    #if os(iOS)
    @State var showCameraPicker = false
    #endif
    /// Cached `HCClipboard.hasImages`; reading the pasteboard in `body` is a cross-process IPC on
    /// every render (RFC-0003 P0-2). Refreshed on appear, pasteboard changes and app activation.
    @State var pasteboardHasImages = false
    /// Hold-to-talk on the mic (persona's held mic): held, locked by sliding up, or neither.
    @State var micHold: HCMicHoldPhase = .idle
    /// The long-draft page editor (persona's full-page composer).
    @State var showPageEditor = false
    #if canImport(UIKit)
    @State var compositionCommitter = HCComposerCompositionCommitter()
    #endif

    var isDesktopLayout: Bool {
        #if canImport(UIKit)
        UIDevice.current.userInterfaceIdiom != .phone
        #else
        true
        #endif
    }

    var isCompactWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    @discardableResult
    func armPostSendCardHold() -> UInt64 {
        postSendHoldGeneration &+= 1
        let generation = postSendHoldGeneration
        holdCardAfterSend = true
        postSendHoldTask?.cancel()
        postSendHoldTask = Task { @MainActor in
            try? await Task.sleep(for: HCComposerPostSendHoldPolicy.holdDuration)
            guard !Task.isCancelled, postSendHoldGeneration == generation else { return }
            holdCardAfterSend = false
            postSendHoldTask = nil
        }
        return generation
    }

    func releasePostSendCardHold() {
        postSendHoldGeneration &+= 1
        postSendHoldTask?.cancel()
        postSendHoldTask = nil
        if holdCardAfterSend {
            holdCardAfterSend = false
        }
    }

    #if !canImport(UIKit) && canImport(AppKit)
    private var hasMacMarkedText: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    func syncMacCaretSelection(for text: String, expectedTextView: NSTextView? = nil) {
        guard HCComposerAutocompleteTrigger.containsTriggerCandidate(text) else {
            if composerCaretSelection != .endOfText {
                composerCaretSelection = .endOfText
            }
            return
        }
        guard textFieldFocused,
              let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
              expectedTextView == nil || textView === expectedTextView,
              textView.string == text else {
            if composerCaretSelection != .endOfText {
                composerCaretSelection = .endOfText
            }
            return
        }
        let range = textView.selectedRange()
        let nextSelection: HCComposerCaretSelection = range.length == 0
            ? .caret(utf16Offset: range.location)
            : .rangeSelection
        if composerCaretSelection != nextSelection {
            composerCaretSelection = nextSelection
        }
    }
    #endif

    func triggerSendDraft(mode: FollowUpMode? = nil) {
        guard let submissionToken = scene.beginDraftSubmission() else { return }
        let wasFocused = isComposerFocused.wrappedValue
        let originSessionKey = scene.activeSessionKey
        let holdGeneration: UInt64?
        if HCComposerPostSendHoldPolicy.shouldHoldCardOnSend(
            isDesktop: isDesktopLayout,
            isKeyboardActive: isKeyboardActive,
            isComposerFocused: wasFocused
        ) {
            holdGeneration = armPostSendCardHold()
        } else {
            holdGeneration = nil
        }
        #if canImport(UIKit)
        compositionCommitter.commit()
        #elseif canImport(AppKit)
        if textFieldFocused,
           let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
           textView.hasMarkedText() {
            textView.unmarkText()
            let committed = textView.string
            textView.inputContext?.discardMarkedText()
            if committed != scene.composerText {
                scene.composerText = committed
            }
        }
        #endif
        HCHaptics.medium()
        let scope = scene.timingScope
        let priorTailId = scene.activeMessages.last?.id
        let priorFollowUpCount = scene.activeFollowUps.count
        let timingToken = HCInteractionTiming.begin(.messageSend, scope: scope)
        Task {
            let didSend = await scene.sendCurrentDraft(mode: mode, submissionToken: submissionToken)
            if didSend,
               let holdGeneration,
               holdCardAfterSend,
               postSendHoldGeneration == holdGeneration,
               scene.activeSessionKey == originSessionKey,
               liveKeyboardActive,
               HCComposerPostSendHoldPolicy.shouldRestoreFocusAfterSend(
                   isDesktop: isDesktopLayout,
                   isKeyboardActive: liveKeyboardActive,
                   wasComposerFocused: wasFocused
               ),
               !isComposerFocused.wrappedValue {
                isComposerFocused.wrappedValue = true
            }
            let latestTail = scene.activeMessages.last
            if HCInteractionTimingPolicy.shouldCancelMessageSendAfterCompletion(
                didSend: didSend,
                priorTailId: priorTailId,
                currentTailId: latestTail?.id,
                currentTailIsFromAssistant: latestTail?.isFromMe,
                currentTailMatchesLocalDraft: scene.isLocalOutgoingTailMessage(latestTail),
                priorFollowUpCount: priorFollowUpCount,
                currentFollowUpCount: scene.activeFollowUps.count
            ) {
                HCInteractionTiming.cancel(.messageSend, scope: scope, matchingToken: timingToken)
            }
        }
    }

    var activeModelLabel: String {
        if let selection = scene.activeModelSelection {
            return selection.triggerLabel
        }
        let raw = scene.activeModelSummary.model
        if raw.isEmpty { return "自动模型" }
        if let match = scene.activeModelOptions.first(where: { $0.model == raw }) {
            return match.displayName
        }
        return raw.components(separatedBy: "/").last ?? raw
    }

    private var remainingImageSlots: Int {
        max(1, 10 - scene.composerAttachments.count)
    }

    private func trackPasteboardImages() async {
        pasteboardHasImages = HCClipboard.hasImages
        for await _ in HCClipboard.imageAvailabilityChanges() {
            pasteboardHasImages = HCClipboard.hasImages
        }
    }

    var body: some View {
        @Bindable var bindableScene = scene
        let streaming = runState.running
        let stopping = runState.stopping
        let queuedItems = scene.activeFollowUps
        // Zero-allocation non-whitespace check avoids copying long drafts on every render.
        let hasText = scene.composerText.contains { !$0.isWhitespace }
        let hasAttachments = !scene.composerAttachments.isEmpty || !scene.composerPastedBlocks.isEmpty
        let canSend = hasText || hasAttachments

        let autocompleteTrigger = activeAutocompleteTrigger
        // Only read store skill/file catalogs when an autocomplete trigger is actually active.
        let autocompleteOptions = autocompleteTrigger.map {
            ComposerAutocompleteOverlay.choices(trigger: $0, store: store, scene: scene)
        } ?? []
        let autocompleteOptionsCount = autocompleteOptions.count
        let showsAutocompleteOverlay = ComposerAutocompletePolicy.rendersOverlay(
            trigger: autocompleteTrigger,
            optionsCount: autocompleteOptionsCount
        )
        let canNavigateAutocomplete = ComposerAutocompletePolicy.canNavigateChoices(
            trigger: autocompleteTrigger,
            optionsCount: autocompleteOptionsCount
        )
        let escapeCommandActive = showsAutocompleteOverlay || scene.replyingToMessage != nil || (streaming && !stopping)
        let isDesktop = isDesktopLayout
        let presentation = HCComposerPresentation.resolve(
            isDesktop: isDesktop,
            focused: isKeyboardActive || isComposerFocused.wrappedValue,
            hasDraft: hasText,
            hasAttachments: hasAttachments || scene.replyingToMessage != nil,
            hasQueuedItems: !queuedItems.isEmpty,
            holdingCardAfterSend: holdCardAfterSend
        )
        let isCapsule = presentation == .capsule
        let toolbarLayout = HCComposerToolbarPolicy.resolve(
            isCompactWidth: isCompactWidth,
            isKeyboardActive: isKeyboardActive,
            isStreaming: streaming,
            isStopping: stopping,
            hasDraft: canSend,
            isSteerMode: scene.composerFollowUpMode == .steer
        )

        VStack(spacing: isKeyboardActive ? 0 : 6) {
            ComposerVoiceStatusBar(
                voiceDictation: voiceDictation,
                micHoldHint: micHoldHint
            )

            if showsAutocompleteOverlay, let autocompleteTrigger {
                let capturedDismissKey = autocompleteTrigger.dismissKey
                let capturedSessionKey = scene.activeSessionKey
                ComposerAutocompleteOverlay(
                    trigger: autocompleteTrigger,
                    options: autocompleteOptions,
                    selection: autocompleteSelection,
                    maxHeight: ComposerAutocompletePolicy.maxHeight(isKeyboardActive: isKeyboardActive, isPhone: !isDesktop),
                    onDismiss: { _ = dismissCompletion() }
                ) { replacement, _ in
                    _ = applyAutocompleteReplacement(
                        replacement,
                        expectedDismissKey: capturedDismissKey,
                        expectedSessionKey: capturedSessionKey
                    )
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            VStack(alignment: .leading, spacing: 0) {
                if !queuedItems.isEmpty {
                    QueuedFollowUpsPanel(items: queuedItems, isKeyboardActive: isKeyboardActive)
                    Divider()
                        .overlay(palette.border.opacity(0.45))
                }

                let textLineLimit = HCComposerLayoutPolicy.composerLineLimit(
                    isKeyboardActive: isKeyboardActive,
                    hasQueuedItems: !queuedItems.isEmpty
                )
                let textMinHeight = HCComposerLayoutPolicy.composerTextMinHeight(
                    isKeyboardActive: isKeyboardActive,
                    hasQueuedItems: !queuedItems.isEmpty
                )

                if let replying = scene.replyingToMessage {
                    replyQuoteBar(replying)
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                        // Slides in from under the card's top edge (persona / Telegram's reply bar).
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                VStack(alignment: .leading, spacing: isCapsule ? 0 : 8) {
                    ComposerAttachmentPreviewStrip(
                        attachments: scene.composerAttachments,
                        onRemove: { id in
                            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                                scene.removeComposerAttachment(id: id)
                            }
                        }
                    )

                    ComposerPastedTextStrip(
                        blocks: scene.composerPastedBlocks,
                        onRemove: { id in
                            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                                scene.removePastedTextBlock(id: id)
                            }
                        },
                        onExpandToComposer: { block in
                            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                                _ = scene.expandPastedTextBlockToComposer(id: block.id)
                            }
                            isComposerFocused.wrappedValue = true
                        }
                    )

                    HStack(alignment: isCapsule ? .center : .bottom, spacing: 6) {
                        if isCapsule {
                            plusMenu(well: true)
                                .transition(.opacity)
                        }
                    Group {
                    #if canImport(UIKit)
                    HCComposerTextView(
                        text: $bindableScene.composerText,
                        isFocused: isComposerFocused,
                        placeholder: HCComposerPlaceholder.text(streaming: streaming, steer: scene.composerFollowUpMode == .steer),
                        lineLimit: textLineLimit.upperBound,
                        minHeight: isCapsule ? HCComposerMetrics.capsuleFieldHeight : textMinHeight,
                        centersSingleLine: isCapsule,
                        contentInsets: {
                            let i = HCComposerLayoutPolicy.composerTextInsets
                            let reserve = !isCapsule && HCComposerPagePolicy.offersPage(scene.composerText) ? HCComposerPagePolicy.reservedTrailing : 0
                            return UIEdgeInsets(top: i.top, left: i.leading, bottom: i.bottom, right: i.trailing + reserve)
                        }(),
                        textColor: palette.textPrimary,
                        placeholderColor: palette.textSecondary,
                        returnKeySends: HCComposerLayoutPolicy.touchReturnKeySends,
                        completionNavigationActive: canNavigateAutocomplete,
                        completionDismissActive: showsAutocompleteOverlay,
                        onReturn: {
                            if applyCompletion() { return true }
                            guard HCComposerLayoutPolicy.touchReturnKeySends else { return false }
                            if canSend && !scene.isSending {
                                triggerSendDraft()
                            }
                            return true
                        },
                        onMoveCompletion: { _ = moveCompletion($0) },
                        onDismissCompletion: { _ = dismissCompletion() },
                        onLargePaste: { text in
                            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) { scene.addPastedTextBlock(text) }
                        },
                        onImagePaste: { pasteComposerImages() },
                        compositionCommitter: compositionCommitter,
                        escapeCommandActive: escapeCommandActive,
                        onCommandReturn: {
                            _ = handleKeyboardShortcut(.commandReturn, canSend: canSend, streaming: streaming, stopping: stopping)
                        },
                        onCommandShiftReturn: {
                            _ = handleKeyboardShortcut(.commandShiftReturn, canSend: canSend, streaming: streaming, stopping: stopping)
                        },
                        onTabCompletion: {
                            _ = handleKeyboardShortcut(.tab, canSend: canSend, streaming: streaming, stopping: stopping)
                        },
                        onEscape: {
                            _ = handleKeyboardShortcut(.escape, canSend: canSend, streaming: streaming, stopping: stopping)
                        },
                        onSelectionChange: { selection in
                            if composerCaretSelection != selection {
                                composerCaretSelection = selection
                            }
                        },
                        selectionResetGeneration: composerSelectionResetGeneration
                    )
                    .overlay(alignment: .topTrailing) {
                        if !isCapsule, HCComposerPagePolicy.offersPage(scene.composerText) {
                            expandToPageButton
                                .transition(.opacity)
                        }
                    }
                    #else
                    TextField(
                        HCComposerPlaceholder.text(streaming: streaming, steer: scene.composerFollowUpMode == .steer),
                        text: $bindableScene.composerText,
                        axis: .vertical
                    )
                    // Plain field inside the composer card: the default bezel plus the accent focus
                    // ring drew a second, orange-outlined box inside the card.
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .focused($textFieldFocused).accessibilityIdentifier("chat-composer-input")
                    .composerImagePasteMonitor(isActive: textFieldFocused) { pasteComposerImages() }
                    .onChange(of: textFieldFocused) { _, value in
                        isComposerFocused.wrappedValue = value
                        #if canImport(AppKit)
                        if value { syncMacCaretSelection(for: scene.composerText) }
                        #endif
                    }
                    .onChange(of: isComposerFocused.wrappedValue) { _, value in textFieldFocused = value }
                    #if canImport(AppKit)
                    .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { note in
                        guard textFieldFocused,
                              let textView = note.object as? NSTextView,
                              let activeResponder = NSApp.keyWindow?.firstResponder as? NSTextView,
                              textView === activeResponder,
                              textView.string == scene.composerText else { return }
                        syncMacCaretSelection(for: scene.composerText, expectedTextView: textView)
                    }
                    #endif
                    .lineLimit(textLineLimit)
                    .frame(minHeight: isCapsule ? 44 : textMinHeight, alignment: .topLeading)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .submitLabel(scene.environment.preferences.appearance.returnKeySendsMessage ? .send : .return)
                    .onKeyPress(.downArrow) {
                        #if canImport(AppKit)
                        guard !hasMacMarkedText else { return .ignored }
                        syncMacCaretSelection(for: scene.composerText)
                        #endif
                        return moveCompletion(1)
                    }
                    .onKeyPress(.upArrow) {
                        #if canImport(AppKit)
                        guard !hasMacMarkedText else { return .ignored }
                        syncMacCaretSelection(for: scene.composerText)
                        #endif
                        return moveCompletion(-1)
                    }
                    .onKeyPress(.tab) {
                        #if canImport(AppKit)
                        let hasMarkedText = hasMacMarkedText
                        syncMacCaretSelection(for: scene.composerText)
                        #else
                        let hasMarkedText = false
                        #endif
                        return handleKeyboardShortcut(
                            .tab,
                            hasMarkedText: hasMarkedText,
                            canSend: canSend,
                            streaming: streaming,
                            stopping: stopping
                        ) ? .handled : .ignored
                    }
                    .onKeyPress(.escape) {
                        #if canImport(AppKit)
                        let hasMarkedText = hasMacMarkedText
                        syncMacCaretSelection(for: scene.composerText)
                        #else
                        let hasMarkedText = false
                        #endif
                        return handleKeyboardShortcut(
                            .escape,
                            hasMarkedText: hasMarkedText,
                            canSend: canSend,
                            streaming: streaming,
                            stopping: stopping
                        ) ? .handled : .ignored
                    }
                    .onSubmit {
                        #if canImport(AppKit)
                        guard !hasMacMarkedText else { return }
                        syncMacCaretSelection(for: scene.composerText)
                        #endif
                        if applyCompletion() { return }
                        guard scene.environment.preferences.appearance.returnKeySendsMessage, canSend && !scene.isSending else { return }
                        triggerSendDraft()
                    }
                    #if os(macOS)
                    .onKeyPress(.return, phases: .down) { press in
                        let hasMarkedText = hasMacMarkedText
                        if press.modifiers.contains(.command) {
                            guard !hasMarkedText else { return .ignored }
                            _ = handleKeyboardShortcut(
                                press.modifiers.contains(.shift) ? .commandShiftReturn : .commandReturn,
                                hasMarkedText: false,
                                canSend: canSend,
                                streaming: streaming,
                                stopping: stopping
                            )
                            return .handled
                        }
                        if !hasMarkedText,
                           !press.modifiers.contains(.shift),
                           !press.modifiers.contains(.option) {
                            syncMacCaretSelection(for: scene.composerText)
                            if applyCompletion() { return .handled }
                        }
                        let action = HCComposerReturnPolicy.macReturnAction(
                            returnKeySendsMessage: scene.environment.preferences.appearance.returnKeySendsMessage,
                            shiftPressed: press.modifiers.contains(.shift),
                            optionPressed: press.modifiers.contains(.option),
                            hasMarkedText: hasMarkedText,
                            canSend: canSend,
                            isSending: scene.isSending
                        )
                        switch action {
                        case .ignore:
                            return .ignored
                        case .insertNewline:
                            if let textView = NSApp.keyWindow?.firstResponder as? NSTextView {
                                textView.insertNewlineIgnoringFieldEditor(nil)
                            } else {
                                scene.composerText.append("\n")
                            }
                            return .handled
                        case .send:
                            triggerSendDraft()
                            return .handled
                        }
                    }
                    #endif
                    #endif
                    }
                    .onChange(of: scene.composerText) { oldValue, newValue in
                        autocompleteSelection = 0
                        #if !canImport(UIKit) && canImport(AppKit)
                        syncMacCaretSelection(for: newValue)
                        #else
                        if !HCComposerAutocompleteTrigger.containsTriggerCandidate(newValue) {
                            composerCaretSelection = .endOfText
                        }
                        #endif
                        dismissedAutocompleteKey = ComposerAutocompletePolicy.dismissedKey(
                            afterTextChange: newValue,
                            selection: composerCaretSelection,
                            current: dismissedAutocompleteKey
                        )
                        voiceDictation.handleComposerTextChanged(from: oldValue, to: newValue)
                        // A composer error clears once you type (Hermex #1695).
                        if voiceDictation.errorMessage != nil, newValue.count > oldValue.count, voiceDictation.state == .idle {
                            voiceDictation.dismissError()
                        }
                    }
                    .onChange(of: composerCaretSelection) { _, newSelection in
                        autocompleteSelection = 0
                        dismissedAutocompleteKey = ComposerAutocompletePolicy.dismissedKey(
                            afterTextChange: scene.composerText,
                            selection: newSelection,
                            current: dismissedAutocompleteKey
                        )
                    }
                    .onChange(of: isComposerFocused.wrappedValue) { _, focused in
                        dismissedAutocompleteKey = ComposerAutocompletePolicy.dismissedKey(afterFocusChange: focused, current: dismissedAutocompleteKey)
                    }
                    .onChange(of: scene.activeSessionKey) { _, _ in
                        releasePostSendCardHold()
                        dismissedAutocompleteKey = nil
                        composerCaretSelection = .endOfText
                        composerSelectionResetGeneration &+= 1
                        #if canImport(UIKit)
                        compositionCommitter.pendingSelectionUTF16Offset = nil
                        #else
                        macCaretRestoreGeneration &+= 1
                        #endif
                    }
                    .onChange(of: isKeyboardActive, initial: true) { oldValue, newValue in
                        liveKeyboardActive = newValue
                        if HCComposerPostSendHoldPolicy.shouldReleaseHold(
                            isKeyboardActive: newValue,
                            wasKeyboardActive: oldValue,
                            manualDismiss: false
                        ) {
                            releasePostSendCardHold()
                        }
                    }
                        // The UIKit field carries its own insets (composerTextInsets); the SwiftUI
                        // TextField (Mac) keeps the outer padding.
                        .padding(.horizontal, isCapsule || !HCPlatform.isMac ? 0 : 14)
                        .padding(.top, isCapsule || !HCPlatform.isMac ? 0 : (hasAttachments ? 4 : (queuedItems.isEmpty ? 12 : 9)))
                        if isCapsule {
                            trailingActions(streaming: streaming, stopping: stopping, canSend: canSend, compact: true, layout: toolbarLayout)
                                .transition(.opacity)
                        }
                    }
                    .padding(.horizontal, isCapsule ? HCComposerMetrics.capsuleInset : 0)
                    .padding(.vertical, isCapsule ? HCComposerMetrics.capsuleVerticalInset : 0)

                    if !isCapsule {
                        HStack(spacing: 4) {
                            plusMenu()
                            if toolbarLayout.showsDismissKeyboardButton {
                                dismissKeyboardButton
                                    .transition(.opacity)
                            }
                            modelControl(layout: toolbarLayout)
                            Spacer(minLength: 4)
                            trailingActions(streaming: streaming, stopping: stopping, canSend: canSend, compact: false, layout: toolbarLayout)
                        }
                        .padding(.horizontal, HCComposerMetrics.rowInset)
                        .padding(.top, 4)
                        .padding(.bottom, HCComposerMetrics.rowInset)
                        .transition(.opacity.combined(with: .offset(y: 6)))
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: HCComposerMetrics.radius, style: .continuous))
            // Glass while it floats over the messages; a flat card with a hairline once the docked
            // keyboard is up, when nothing scrolls behind it (persona #28160).
            .modifier(HCComposerSurface(flat: isKeyboardActive))
            #if os(macOS)
            .onDrop(of: [.image, .fileURL], isTargeted: nil) { providers in
                handleMacImageDrop(providers)
            }
            #endif
            .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: scene.composerAttachments.count)
            .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: scene.replyingToMessage?.id)
            .animation(HCMotion.resolve(HCComposerMotion.keyboard, reduceMotion: reduceMotion), value: presentation)
        }
        .task { await trackPasteboardImages() }
        .sheet(isPresented: $showPageEditor, onDismiss: { isComposerFocused.wrappedValue = true }) {
            ComposerPageEditor(
                text: Binding(get: { scene.composerText }, set: { scene.composerText = $0 }),
                placeholder: HCComposerPlaceholder.text(streaming: runState.running, steer: scene.composerFollowUpMode == .steer),
                canSend: canSend && !scene.isSending,
                send: {
                    showPageEditor = false
                    triggerSendDraft()
                }
            )
        }
        .background { ComposerRunStateObserver(runState: $runState) }
        .sheet(isPresented: $showModelPicker) {
            ModelPickerSheet()
                .presentationDetents([.fraction(0.82), .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(32)
                .presentationBackground(.ultraThinMaterial)
                .hcAdaptiveSheetFrame(minWidth: 500, idealWidth: 560, minHeight: 500, idealHeight: 620)
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: remainingImageSlots,
            matching: .images
        )
        .onChange(of: isSectionActive) { _, active in
            if !active {
                releasePostSendCardHold()
                voiceDictation.cancel()
            }
        }
        .onDisappear {
            releasePostSendCardHold()
            voiceDictation.cancel()
        }
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            let generation = store.loginGeneration
            let targetSessionKey = scene.activeSessionKey
            selectedPhotoItems = []
            Task {
                for item in picked {
                    if let rawData = try? await item.loadTransferable(type: Data.self),
                       let attachment = await ChatImageCodec.makeOutgoingAttachmentOffMain(from: rawData) {
                        scene.addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                    }
                }
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showCameraPicker) {
            let generation = store.loginGeneration
            let targetSessionKey = scene.activeSessionKey
            CameraImagePickerSheet { rawData in
                Task {
                    if let attachment = await ChatImageCodec.makeOutgoingAttachmentOffMain(from: rawData, fileName: "camera.jpg") {
                        scene.addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                    }
                }
            }
            .ignoresSafeArea()
        }
        #endif
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                let scope = store.taskScope
                let targetSessionKey = scene.activeSessionKey
                store.taskScope.spawn {
                    guard scope.isActive, scene.activeSessionKey == targetSessionKey else { return }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        let data = try await OffMainWork.run(priority: .userInitiated) { try Data(contentsOf: url) }
                        let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                        await scene.uploadFileToActiveWorkspace(
                            fileName: url.lastPathComponent,
                            data: data,
                            mimeType: mimeType,
                            insertReference: true,
                            sessionKey: targetSessionKey
                        )
                    } catch {
                        store.chatError = "读取文件失败：\(error.localizedDescription)"
                    }
                }
            case let .failure(error):
                let message = error.localizedDescription
                let scope = store.taskScope
                store.taskScope.spawn {
                    guard scope.isActive else { return }
                    store.chatError = "选择文件失败：\(message)"
                }
            }
        }
    }
}

struct ComposerRunState: Equatable {
    var running = false
    var stopping = false
}

/// Zero-size leaf: reads the reducer-derived run flags and writes them up only when they change.
private struct ComposerRunStateObserver: View {
    @Environment(SceneSession.self) private var scene
    @Binding var runState: ComposerRunState

    var body: some View {
        let current = ComposerRunState(running: scene.isActiveSessionRunning, stopping: scene.isActiveSessionStopping)
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: current, initial: true) { _, value in
                if runState != value { runState = value }
            }
    }
}
