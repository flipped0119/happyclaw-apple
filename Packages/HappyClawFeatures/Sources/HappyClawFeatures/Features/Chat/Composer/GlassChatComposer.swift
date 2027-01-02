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
    @Environment(\.verticalSizeClass) var verticalSizeClass
    #endif
    var isComposerFocused: Binding<Bool>
    var isKeyboardActive: Bool
    var isSoftwareKeyboardVisible: Bool = false
    /// True when mounted in the dedicated lower `.secondary` pane of Duo Tabletop Posture,
    /// keeping the comfortable editing `.card` open at rest without altering normal mobile `.capsule`.
    var isTabletopDeck: Bool = false
    var pendingCompactAttachAction: Binding<CompactAttachAction?> = .constant(nil)
    var isComposerModalPresented: Binding<Bool> = .constant(false)

    @State var autocompleteSelection = 0
    @State var dismissedAutocompleteKey: String?
    @State var composerCaretSelection: HCComposerCaretSelection = .endOfText
    #if !canImport(UIKit)
    @FocusState var textFieldFocused: Bool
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
    @GestureState private var isSwipeDismissDragActive = false
    @State private var swipeDismissTracker = HCComposerSwipeDismissTracker()
    #endif

    var isDesktopLayout: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .regular
        #else
        true
        #endif
    }

    /// Only macOS desktop and the dedicated Duo Tabletop lower input deck keep `.card` at rest.
    /// Normal iPhone, iPhone Duo (outer & flat unfolded), and iPad all rest as a 48pt single-row `.capsule`.
    var keepsCardPresentationAtRest: Bool {
        isTabletopDeck || HCComposerPresentation.keepsCardAtRest(isMac: HCPlatform.isMac)
    }

    var isCompactWidth: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    var isCompactHeight: Bool {
        #if canImport(UIKit)
        verticalSizeClass == .compact || horizontalSizeClass == .compact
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
    var hasMacMarkedText: Bool {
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
            isDesktop: keepsCardPresentationAtRest,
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
                   isDesktop: keepsCardPresentationAtRest,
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

    private var hasPresentedModal: Bool {
        #if os(iOS)
        showModelPicker || showPhotoPicker || showFileImporter || showCameraPicker || showPageEditor
        #else
        showModelPicker || showPhotoPicker || showFileImporter || showPageEditor
        #endif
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
        let streaming = runState.running
        let stopping = runState.stopping
        let queuedItems = scene.activeFollowUps
        // Observe quantized O(1) draft boundaries instead of raw `composerText` so ordinary typing
        // never triggers outer `GlassChatComposer.body` redraws.
        let draftBoundaries = scene.composerDraftBoundaries
        let hasText = !draftBoundaries.isEmpty
        let offersPageEditor = draftBoundaries.offersPageEditor
        let hasAttachments = !scene.composerAttachments.isEmpty || !scene.composerPastedBlocks.isEmpty
        let canSend = hasText || hasAttachments

        // Only read `composerText` and store skill/file catalogs when a `/` or `@` candidate is
        // actually present while focused.
        let autocompleteTrigger = (draftBoundaries.hasAutocompleteCandidate && isComposerFocused.wrappedValue)
            ? activeAutocompleteTrigger
            : nil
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
        let escapeCommandActive = HCWindowCommandPolicy.isComposerEscapeCommandActive(
            showsAutocompleteOverlay: showsAutocompleteOverlay,
            hasReplyQuote: scene.replyingToMessage != nil,
            isRunning: streaming,
            isStopping: stopping,
            modal: scene.escapeModalState
        )
        let isEditingQueuedItem: Bool = {
            guard let editingId = scene.sidebarTransientState.queuedFollowUpEditingId else { return false }
            let editingSessionKey = scene.sidebarTransientState.queuedFollowUpEditingSessionKey
            return (editingSessionKey == nil || editingSessionKey == scene.activeSessionKey)
                && queuedItems.contains(where: { $0.id == editingId })
        }()
        let composerFocusedForPresentation = HCComposerPresentation.isComposerFocusedForPresentation(
            isComposerFieldFocused: isComposerFocused.wrappedValue,
            isKeyboardActive: isKeyboardActive,
            isEditingQueuedItem: isEditingQueuedItem
        )
        let presentation = HCComposerPresentation.resolve(
            isDesktop: keepsCardPresentationAtRest,
            focused: composerFocusedForPresentation,
            hasDraft: hasText,
            hasAttachments: hasAttachments || scene.replyingToMessage != nil,
            hasQueuedItems: !queuedItems.isEmpty,
            holdingCardAfterSend: holdCardAfterSend
        )
        let isCapsule = presentation == .capsule
        let queuedTrayPlacement = HCComposerQueuedTrayPlacement.resolve(
            keepsCardAtRest: keepsCardPresentationAtRest,
            hasQueuedItems: !queuedItems.isEmpty
        )
        let toolbarLayout = HCComposerToolbarPolicy.resolve(
            isCompactWidth: isCompactWidth,
            isKeyboardActive: isKeyboardActive,
            isSoftwareKeyboardVisible: isSoftwareKeyboardVisible,
            isStreaming: streaming,
            isStopping: stopping,
            hasDraft: canSend,
            isSteerMode: scene.composerFollowUpMode == .steer
        )

        VStack(spacing: isKeyboardActive ? 0 : HCComposerMetrics.queuedTrayCapsuleSpacing) {
            GlassChatComposerAuxBanners(
                voiceDictation: voiceDictation,
                showsAutocompleteOverlay: showsAutocompleteOverlay,
                autocompleteTrigger: autocompleteTrigger,
                autocompleteOptions: autocompleteOptions,
                autocompleteSelection: autocompleteSelection,
                isKeyboardActive: isKeyboardActive,
                isCompactHeight: isCompactHeight,
                activeSessionKey: scene.activeSessionKey,
                onDismissAutocomplete: { _ = dismissCompletion() },
                onApplyReplacement: { replacement, expectedDismissKey, expectedSessionKey in
                    _ = applyAutocompleteReplacement(
                        replacement,
                        expectedDismissKey: expectedDismissKey,
                        expectedSessionKey: expectedSessionKey
                    )
                }
            )

            if queuedTrayPlacement == .detachedAboveComposer {
                #if canImport(UIKit)
                GlassChatComposerDetachedQueuedTray(
                    queuedItems: queuedItems,
                    isKeyboardActive: isKeyboardActive,
                    flatSurface: isSoftwareKeyboardVisible
                )
                .padding(.bottom, isKeyboardActive ? HCComposerMetrics.queuedTrayCapsuleSpacing : 0)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                #else
                GlassChatComposerDetachedQueuedTray(
                    queuedItems: queuedItems,
                    isKeyboardActive: isKeyboardActive,
                    flatSurface: false
                )
                .padding(.bottom, isKeyboardActive ? HCComposerMetrics.queuedTrayCapsuleSpacing : 0)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                #endif
            }

            VStack(alignment: .leading, spacing: 0) {
                if queuedTrayPlacement == .fusedInsideCard {
                    GlassChatComposerQueuedTray(
                        queuedItems: queuedItems,
                        isKeyboardActive: isKeyboardActive
                    )
                }

                let textLineLimit = ChatTabletopDeckPolicy.composerLineLimit(
                    isTabletopDeck: isTabletopDeck,
                    isKeyboardActive: isKeyboardActive,
                    isSoftwareKeyboardVisible: isSoftwareKeyboardVisible,
                    hasQueuedItems: !queuedItems.isEmpty
                )
                let baseTextMinHeight = HCComposerLayoutPolicy.composerTextMinHeight(
                    isKeyboardActive: isKeyboardActive,
                    hasQueuedItems: !queuedItems.isEmpty
                )
                let textMinHeight = ChatTabletopDeckPolicy.composerTextMinHeight(
                    isTabletopDeck: isTabletopDeck,
                    isSoftwareKeyboardVisible: isSoftwareKeyboardVisible,
                    baseMinHeight: baseTextMinHeight
                )

                if let replying = scene.replyingToMessage {
                    replyQuoteBar(replying)
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                        // Slides in from under the card's top edge (persona / Telegram's reply bar).
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                VStack(alignment: .leading, spacing: 0) {
                    if hasAttachments {
                        GlassChatComposerMediaStrips(
                            scene: scene,
                            reduceMotion: reduceMotion,
                            isComposerFocused: isComposerFocused
                        )
                        .padding(.top, 8)
                        .padding(.bottom, 4)
                    }

                    HStack(alignment: isCapsule ? .center : .bottom, spacing: 6) {
                        if isCapsule {
                            capsulePlusMenuButton
                                .transition(.opacity)
                        }
                        composerInputLeaf(
                            streaming: streaming,
                            stopping: stopping,
                            canSend: canSend,
                            isCapsule: isCapsule,
                            offersPageEditor: offersPageEditor,
                            textLineLimit: textLineLimit,
                            textMinHeight: textMinHeight,
                            canNavigateAutocomplete: canNavigateAutocomplete,
                            showsAutocompleteOverlay: showsAutocompleteOverlay,
                            escapeCommandActive: escapeCommandActive
                        )
                        // The UIKit field carries its own insets (composerTextInsets); the SwiftUI
                        // TextField (Mac) keeps the outer padding.
                        .padding(.horizontal, isCapsule || !HCPlatform.isMac ? 0 : 14)
                        .padding(.top, isCapsule || !HCPlatform.isMac ? 0 : (hasAttachments ? 4 : (queuedItems.isEmpty ? 10 : 8)))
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
                            modelControl(layout: toolbarLayout)
                            Spacer(minLength: 4)
                            #if canImport(UIKit)
                            if toolbarLayout.showsDismissKeyboardButton {
                                dismissKeyboardToolbarButton
                            }
                            #endif
                            trailingActions(streaming: streaming, stopping: stopping, canSend: canSend, compact: false, layout: toolbarLayout)
                        }
                        .padding(.horizontal, HCComposerMetrics.rowInset)
                        .padding(.top, 0)
                        .padding(.bottom, HCComposerMetrics.toolbarBottomInset)
                        .animation(HCMotion.resolve(HCComposerMotion.swap, reduceMotion: reduceMotion), value: toolbarLayout.showsDismissKeyboardButton)
                        .transition(.opacity.combined(with: .offset(y: 6)))
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: HCComposerMetrics.radius, style: .continuous))
            // Pure translucent Liquid Glass while floating over full-bleed messages; switches to a
            // readable flat card only when a docked software keyboard physically sits beneath it.
            #if canImport(UIKit)
            .modifier(HCComposerSurface(flat: isSoftwareKeyboardVisible || isTabletopDeck))
            #else
            .modifier(HCComposerSurface(flat: false))
            #endif
            #if canImport(UIKit)
            .simultaneousGesture(
                DragGesture(minimumDistance: 16, coordinateSpace: .local)
                    .onChanged { _ in
                        swipeDismissTracker.recordChange(
                            gestureWasActive: isSwipeDismissDragActive,
                            isAtTop: isComposerTextAtTopForSwipeDismiss
                        )
                    }
                    .updating($isSwipeDismissDragActive) { _, state, _ in
                        state = true
                    }
                    .onEnded { value in
                        let eligible = swipeDismissTracker.consumeOnEnd(
                            isAtTop: isComposerTextAtTopForSwipeDismiss
                        )
                        if eligible,
                           HCComposerSwipeDismissPolicy.shouldDismiss(
                               translation: value.translation,
                               predictedEndTranslation: value.predictedEndTranslation,
                               isKeyboardActive: isSoftwareKeyboardVisible || isComposerFocused.wrappedValue
                           ) {
                            dismissKeyboardViaAccessibility()
                        }
                    }
            )
            #endif
            .accessibilityAction(named: Text("收起键盘")) {
                dismissKeyboardViaAccessibility()
            }
            #if os(macOS)
            .onDrop(of: [.image, .fileURL], isTargeted: nil) { providers in
                handleMacImageDrop(providers)
            }
            #endif
            .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: scene.composerAttachments.count)
            .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: scene.replyingToMessage?.id)
        }
        .animation(HCMotion.resolve(HCComposerMotion.keyboard, reduceMotion: reduceMotion), value: presentation)
        .onChange(of: queuedItems.isEmpty) { _, isEmpty in
            if isEmpty, scene.sidebarTransientState.queuedFollowUpsCollapsed {
                scene.sidebarTransientState.queuedFollowUpsCollapsed = false
            }
        }
        .padding(
            HCDuoOuterLayoutPolicy.composerVerticalBarCompensation(
                isCompactWidth: isCompactWidth,
                verticalToolbarEdge: toolbarVerticalEdge
            )
        )
        .background {
            composerModalsHost
        }
    }

    private var capsulePlusMenuButton: some View {
        #if canImport(UIKit)
        let cameraBinding = $showCameraPicker
        #else
        let cameraBinding = Binding.constant(false)
        #endif
        return GlassChatComposerCapsulePlusMenu(
            scene: scene,
            activeModelLabel: activeModelLabel,
            isUploadingFile: store.isUploadingFile,
            pasteboardHasImages: pasteboardHasImages,
            isComposerFocused: isComposerFocused,
            isComposerModalPresented: isComposerModalPresented,
            showModelPicker: $showModelPicker,
            showFileImporter: $showFileImporter,
            showPhotoPicker: $showPhotoPicker,
            showCameraPicker: cameraBinding,
            onPasteImages: {
                if !pasteComposerImages() {
                    store.showToast("剪贴板中没有可用图片")
                }
            },
            onShowToast: { store.showToast($0) }
        )
    }

    private var composerModalsHost: some View {
        #if canImport(UIKit)
        let cameraBinding = $showCameraPicker
        #else
        let cameraBinding = Binding.constant(false)
        #endif
        return GlassChatComposerModalsHost(
            store: store,
            scene: scene,
            isSectionActive: isSectionActive,
            isKeyboardActive: isKeyboardActive,
            hasPresentedModal: hasPresentedModal,
            remainingImageSlots: remainingImageSlots,
            isRunning: runState.running,
            composerCaretSelection: composerCaretSelection,
            isComposerFocused: isComposerFocused,
            pendingCompactAttachAction: pendingCompactAttachAction,
            isComposerModalPresented: isComposerModalPresented,
            runState: $runState,
            showPageEditor: $showPageEditor,
            showModelPicker: $showModelPicker,
            showPhotoPicker: $showPhotoPicker,
            selectedPhotoItems: $selectedPhotoItems,
            showFileImporter: $showFileImporter,
            showCameraPicker: cameraBinding,
            onTrackPasteboardImages: { await trackPasteboardImages() },
            onTriggerSendDraft: { triggerSendDraft() },
            onCaretSelectionChanged: { newSelection in
                autocompleteSelection = 0
                dismissedAutocompleteKey = ComposerAutocompletePolicy.dismissedKey(
                    afterTextChange: scene.composerText,
                    selection: newSelection,
                    current: dismissedAutocompleteKey
                )
            },
            onFocusChanged: { focused in
                dismissedAutocompleteKey = ComposerAutocompletePolicy.dismissedKey(
                    afterFocusChange: focused,
                    current: dismissedAutocompleteKey
                )
            },
            onActiveSessionChanged: {
                releasePostSendCardHold()
                dismissedAutocompleteKey = nil
                composerCaretSelection = .endOfText
                composerSelectionResetGeneration &+= 1
                #if canImport(UIKit)
                compositionCommitter.pendingSelectionUTF16Offset = nil
                #else
                macCaretRestoreGeneration &+= 1
                #endif
            },
            onKeyboardActiveChanged: { oldValue, newValue in
                liveKeyboardActive = newValue
                if HCComposerPostSendHoldPolicy.shouldReleaseHold(
                    isKeyboardActive: newValue,
                    wasKeyboardActive: oldValue,
                    manualDismiss: false
                ) {
                    releasePostSendCardHold()
                }
            },
            onDeactivateOrDisappear: { isDisappear in
                releasePostSendCardHold()
                voiceDictation.cancel()
                if isDisappear {
                    if isComposerModalPresented.wrappedValue {
                        isComposerModalPresented.wrappedValue = false
                    }
                    if scene.composerModalPresented {
                        scene.composerModalPresented = false
                    }
                }
            }
        )
    }

    #if canImport(UIKit)
    private var isComposerTextAtTopForSwipeDismiss: Bool {
        guard let textView = compositionCommitter.view else { return true }
        return HCComposerSwipeDismissGate.canDismissKeyboard(
            isTextScrollable: textView.isScrollEnabled
                && textView.contentSize.height > textView.bounds.height + 1,
            contentOffsetY: textView.contentOffset.y,
            topAdjustedInset: textView.adjustedContentInset.top,
            isTextViewDecelerating: textView.isDecelerating
        )
    }
    #endif
}

/// Gesture-lifecycle tracker for composer pull-down keyboard dismissal.
/// Pairing `@GestureState` (`gestureWasActive`) with `recordChange` guarantees that a cancelled
/// drag never leaves stale `startedAtTop` state behind for the next pull gesture.
struct HCComposerSwipeDismissTracker: Equatable, Sendable {
    private(set) var startedAtTop: Bool?

    mutating func recordChange(gestureWasActive: Bool, isAtTop: Bool) {
        if !gestureWasActive || startedAtTop == nil {
            startedAtTop = isAtTop
        }
    }

    mutating func consumeOnEnd(isAtTop: Bool) -> Bool {
        defer { startedAtTop = nil }
        return (startedAtTop ?? isAtTop) && isAtTop
    }
}

/// Pure gate preventing pull-down keyboard dismissal from firing while the user is scrolling back up
/// through a multi-line draft inside the composer text view.
enum HCComposerSwipeDismissGate {
    static func canDismissKeyboard(
        isTextScrollable: Bool,
        contentOffsetY: CGFloat,
        topAdjustedInset: CGFloat,
        isTextViewDecelerating: Bool
    ) -> Bool {
        guard isTextScrollable else { return true }
        guard !isTextViewDecelerating,
              contentOffsetY.isFinite,
              topAdjustedInset.isFinite else {
            return false
        }
        return contentOffsetY <= -topAdjustedInset + 1
    }
}

struct ComposerRunState: Equatable {
    var running = false
    var stopping = false
}

/// Zero-size leaf: reads the reducer-derived run flags and writes them up only when they change.
struct ComposerRunStateObserver: View {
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
