import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Lightweight slash (`/`) command and `@` workspace-file autocomplete panel shown above
/// `GlassChatComposer` (modeled after Scarf `IOSSlashCommandMenu` & Hermex `ComposerSlashTrigger`, MIT).
enum ComposerAutocompleteTrigger: Equatable {
    case slash(query: String, range: Range<String.Index>)
    case file(query: String, range: Range<String.Index>)

    var query: String {
        switch self {
        case let .slash(query, _), let .file(query, _): query
        }
    }

    var range: Range<String.Index> {
        switch self {
        case let .slash(_, range), let .file(_, range): range
        }
    }

    /// Value-stable identity independent of `String.Index` so dismissed state never retains indices
    /// across string mutations.
    var dismissKey: String {
        switch self {
        case let .slash(query, _): "slash:\(query)"
        case let .file(query, _): "file:\(query)"
        }
    }

    var tokenText: String {
        switch self {
        case let .slash(query, _): "/\(query)"
        case let .file(query, _): "@\(query)"
        }
    }

    private static func wrap(_ core: HCComposerAutocompleteTrigger?) -> ComposerAutocompleteTrigger? {
        switch core {
        case let .slash(query, range): .slash(query: query, range: range)
        case let .file(query, range): .file(query: query, range: range)
        case nil: nil
        }
    }

    static func detect(in text: String) -> ComposerAutocompleteTrigger? {
        wrap(HCComposerAutocompleteTrigger.detect(in: text))
    }

    static func detect(in text: String, cursor: String.Index) -> ComposerAutocompleteTrigger? {
        wrap(HCComposerAutocompleteTrigger.detect(in: text, cursor: cursor))
    }

    static func detect(in text: String, utf16Offset: Int?) -> ComposerAutocompleteTrigger? {
        wrap(HCComposerAutocompleteTrigger.detect(in: text, utf16Offset: utf16Offset))
    }

    static func detect(in text: String, selection: HCComposerCaretSelection) -> ComposerAutocompleteTrigger? {
        wrap(HCComposerAutocompleteTrigger.detect(in: text, selection: selection))
    }

    static func applying(
        replacement: String,
        to text: String,
        range: Range<String.Index>
    ) -> HCComposerAutocompleteTrigger.ReplacementResult? {
        HCComposerAutocompleteTrigger.applying(replacement: replacement, to: text, range: range)
    }

    static func applying(
        replacement: String,
        to text: String,
        selection: HCComposerCaretSelection,
        expectedDismissKey: String
    ) -> HCComposerAutocompleteTrigger.ReplacementResult? {
        HCComposerAutocompleteTrigger.applying(
            replacement: replacement,
            to: text,
            selection: selection,
            expectedDismissKey: expectedDismissKey
        )
    }
}

struct ComposerSlashOption: Identifiable, Equatable {
    let id: String
    let command: String
    let title: String
    let subtitle: String
    let systemImage: String
}

struct ComposerAutocompleteChoice: Identifiable {
    let id: String
    let replacement: String
    let title: String
    let subtitle: String
}

/// Visibility, key-interception, and vertical room policy for the nonmodal `/` and `@` autocomplete menu.
enum ComposerAutocompletePolicy {
    /// Only shows the autocomplete overlay when the composer field itself holds focus (switching focus
    /// to in-chat search or another text field hides it even while the software keyboard remains up).
    static func isVisible(
        trigger: ComposerAutocompleteTrigger?,
        dismissedKey: String?,
        isComposerFocused: Bool
    ) -> Bool {
        guard isComposerFocused, let trigger else { return false }
        return trigger.dismissKey != dismissedKey
    }

    /// Dismissed state after the draft changes: kept only while the active token at the cursor is
    /// the same one the user dismissed; typing into another trigger (or clearing it) shows the menu again.
    static func dismissedKey(afterTextChange text: String, current: String?) -> String? {
        dismissedKey(afterTextChange: text, cursorUTF16Offset: nil, current: current)
    }

    static func dismissedKey(
        afterTextChange text: String,
        cursorUTF16Offset: Int?,
        current: String?
    ) -> String? {
        let selection: HCComposerCaretSelection = cursorUTF16Offset.map { .caret(utf16Offset: $0) } ?? .endOfText
        return dismissedKey(afterTextChange: text, selection: selection, current: current)
    }

    static func dismissedKey(
        afterTextChange text: String,
        selection: HCComposerCaretSelection,
        current: String?
    ) -> String? {
        guard let current,
              ComposerAutocompleteTrigger.detect(in: text, selection: selection)?.dismissKey == current else {
            return nil
        }
        return current
    }

    /// Losing composer focus forgets the dismissal so refocusing on the same token shows the menu.
    static func dismissedKey(afterFocusChange focused: Bool, current: String?) -> String? {
        focused ? current : nil
    }

    /// True when the overlay actually renders visible content (either candidate rows or the `.file` empty-state banner).
    /// Empty `.slash` triggers (e.g. exact `/clear` or unknown `/foo`) render nothing and must not intercept keys.
    static func rendersOverlay(trigger: ComposerAutocompleteTrigger?, optionsCount: Int) -> Bool {
        guard let trigger else { return false }
        if optionsCount > 0 { return true }
        if case .file = trigger { return true }
        return false
    }

    /// Up/Down navigation keys are only intercepted when there is at least one selectable choice.
    static func canNavigateChoices(trigger: ComposerAutocompleteTrigger?, optionsCount: Int) -> Bool {
        trigger != nil && optionsCount > 0
    }

    /// Escape dismisses only when a visible overlay is on screen and no IME composition is active.
    static func canDismissWithEscape(
        trigger: ComposerAutocompleteTrigger?,
        optionsCount: Int,
        hasMarkedText: Bool
    ) -> Bool {
        !hasMarkedText && rendersOverlay(trigger: trigger, optionsCount: optionsCount)
    }

    /// Keeps the menu unclipped above the software keyboard in compact height/width windows
    /// while leaving generous vertical room in regular-height windows.
    static func maxHeight(isKeyboardActive: Bool, isCompactHeight: Bool) -> CGFloat {
        isCompactHeight && isKeyboardActive ? 168 : 220
    }
}

struct ComposerAutocompleteOverlay: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let trigger: ComposerAutocompleteTrigger
    /// Precomputed by the composer once per render so filtering doesn't run twice per keystroke.
    let options: [ComposerAutocompleteChoice]
    let selection: Int
    let maxHeight: CGFloat
    var onDismiss: (() -> Void)? = nil
    let onApplyReplacement: (String, Range<String.Index>) -> Void

    static func choices(
        trigger: ComposerAutocompleteTrigger?,
        store: AppStore,
        scene: SceneSession? = nil
    ) -> [ComposerAutocompleteChoice] {
        guard let trigger else { return [] }
        let composerText = scene?.composerText ?? store.composerText
        let autocompleteFiles = scene?.activeAutocompleteFiles ?? store.activeAutocompleteFiles
        let query: String
        let all: [ComposerAutocompleteChoice]
        switch trigger {
        case let .slash(q, _):
            query = q
            all = [
                .init(id: "clear", replacement: "/clear", title: "/clear", subtitle: "清空当前会话上下文"),
                .init(id: "fresh", replacement: "/fresh ", title: "/fresh", subtitle: "开启新窗口并携带交接备注")
            ] + store.skills.filter(\.enabled).map {
                .init(id: "skill:" + $0.id, replacement: "/" + $0.name + " ", title: "/" + $0.name, subtitle: $0.description ?? "调用技能")
            }
        case let .file(q, _):
            query = q
            all = autocompleteFiles.filter { !$0.isDirectory }.map {
                .init(id: $0.path, replacement: "@\"" + $0.path + "\" ", title: $0.name, subtitle: $0.path)
            }
        }
        let tokenText = trigger.tokenText
        if case .slash = trigger,
           all.contains(where: { $0.title == tokenText || $0.title == composerText.trimmingCharacters(in: .whitespacesAndNewlines) }) {
            return []
        }
        return Array(
            all
                .filter { $0.replacement != composerText && $0.replacement != tokenText }
                .filter { query.isEmpty || ($0.title + " " + $0.subtitle).localizedCaseInsensitiveContains(query) }
                .prefix(8)
        )
    }

    static func fileEmptyMessage(query: String, isLoading: Bool) -> String {
        if isLoading { return "正在加载工作区文件…" }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "工作区根目录还没有可引用的文件" : "没有匹配「\(trimmed)」的文件"
    }

    private var fileAutocompleteTaskId: String? {
        guard case .file = trigger, let sessionKey = scene.activeSessionKey else { return nil }
        return sessionKey
    }

    private var overlaySurfaceBackground: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(palette.elevated)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.5)
            )
    }

    var body: some View {
        Group {
            if !options.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                                if index == 0 || (option.id.hasPrefix("skill:") && !options[index - 1].id.hasPrefix("skill:")) {
                                    Text(sectionTitle(option))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(palette.textMuted)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                }
                                Button { apply(option) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(option.title)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(palette.textPrimary)
                                        Text(option.subtitle)
                                            .font(.caption2)
                                            .foregroundStyle(palette.textSecondary)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .background(index == selection ? palette.accent.opacity(0.16) : Color.clear)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                // Keyboard-navigation focus on mouse-down (macOS Full Keyboard Access)
                                // would blur the composer and remove the overlay before the click lands.
                                .focusable(false)
                                .id(option.id)
                                .accessibilityLabel(option.title + "，" + option.subtitle)
                            }
                        }
                    }
                    .frame(maxHeight: maxHeight)
                    .onChange(of: selection) { _, index in
                        if options.indices.contains(index) { proxy.scrollTo(options[index].id) }
                    }
                }
                .background(overlaySurfaceBackground)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("补全建议")
                .accessibilityAction(.escape) { onDismiss?() }
            } else if case let .file(query, _) = trigger {
                // 没有候选时明确说出原因，否则用户分不清是没匹配、还在加载还是功能没响应。
                Label(
                    Self.fileEmptyMessage(query: query, isLoading: scene.isLoadingActiveAutocompleteFiles),
                    systemImage: scene.isLoadingActiveAutocompleteFiles ? "hourglass" : "doc.questionmark"
                )
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 12)
                .background(overlaySurfaceBackground)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityAction(.escape) { onDismiss?() }
            }
        }
        .task(id: fileAutocompleteTaskId) {
            guard fileAutocompleteTaskId != nil,
                  scene.activeAutocompleteFiles.isEmpty,
                  !scene.isLoadingActiveAutocompleteFiles else { return }
            await scene.loadAutocompleteRootFilesForActiveSession()
        }
    }
    private func sectionTitle(_ option: ComposerAutocompleteChoice) -> String {
        if case .file = trigger { return "工作区文件" }
        return option.id.hasPrefix("skill:") ? "技能" : "会话命令"
    }
    private func apply(_ option: ComposerAutocompleteChoice) {
        HCHaptics.light()
        switch trigger {
        case let .slash(_, range), let .file(_, range): onApplyReplacement(option.replacement, range)
        }
    }
}
