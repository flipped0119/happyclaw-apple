import HappyClawCore
import Observation
import SwiftUI

/// Height-affecting UI state of chat rows (folds, disclosures, source/preview toggles), kept at
/// list scope and keyed by message id. LazyVStack drops and rebuilds rows while scrolling; with
/// this state in row `@State` a rebuilt row came back collapsed and then changed height. Here a
/// rebuilt row reads its previous state on its first frame.
///
/// Each key has its own observable flag, so toggling one row re-evaluates only that row.
@MainActor
final class ChatRowUIStateStore {
    @MainActor @Observable
    final class Flag {
        var isOn = false
    }

    /// Bumped when a flag is created, so a row that read a missing key (and saw `false`) is
    /// re-evaluated once that key comes into existence. Creation only happens on a user toggle.
    @MainActor @Observable
    final class Generation {
        var value = 0
    }

    private var flags: [String: Flag] = [:]
    private let generation = Generation()

    @MainActor @Observable
    final class ChoiceBox {
        var value: String?
    }

    private var choices: [String: ChoiceBox] = [:]
    private let choiceGeneration = Generation()
    /// Flags kept before switched-off ones are dropped; a long session never grows without bound.
    nonisolated static let flagLimit = 2_000

    nonisolated static func key(scope: String, part: String) -> String { scope + "|" + part }

    func flag(_ key: String) -> Flag {
        if let existing = flags[key] { return existing }
        if flags.count >= Self.flagLimit { prune() }
        let created = Flag()
        flags[key] = created
        generation.value &+= 1
        return created
    }

    /// Reads without creating an entry: rendering a row never fills the store, only toggling does.
    func isOn(_ key: String) -> Bool {
        if let existing = flags[key] { return existing.isOn }
        _ = generation.value
        #if DEBUG
        // Perf runs of expanded huge code blocks (`--demo-expand-code`).
        if Self.expandsCodeByDefault, key.contains("|code:") { return true }
        #endif
        return false
    }

    #if DEBUG
    nonisolated static let expandsCodeByDefault = ProcessInfo.processInfo.arguments.contains("--demo-expand-code")
    #endif

    /// Drops switched-off flags, except a code block's: a block that opens expanded by default
    /// (it streamed) and that the reader collapsed is kept collapsed by its explicit `false`. Only
    /// when those alone fill most of the store are they dropped too.
    private func prune() {
        flags = flags.filter { $0.value.isOn || Self.isCodeKey($0.key) }
        if flags.count >= Self.flagLimit * 3 / 4 { flags = flags.filter { $0.value.isOn } }
    }

    nonisolated static func isCodeKey(_ key: String) -> Bool { key.contains("|code:") }

    func set(_ key: String, _ value: Bool) {
        if !value, flags[key] == nil { return }
        flag(key).isOn = value
    }

    var count: Int { flags.count }

    // MARK: Code block folds

    /// The last fold or unfold of a long code block, for the list to keep the block's header in
    /// place across the rows it inserts or removes (`ChatCollectionCodeFold`). Not observed: it is
    /// read with the flag change that follows it.
    struct FoldEvent: Equatable {
        let scope: String
        let part: String
        let expanding: Bool
        let token: Int
        /// The block's top in its row (`ChatRowCoordinateSpace`), when the row reported it: the
        /// Mac table, whose rows are whole messages, lands the block's header with it.
        var headerMinYInRow: CGFloat? = nil
    }

    private(set) var lastFold: FoldEvent?

    /// Call just before flipping a code block's flag.
    func noteFold(scope: String?, part: String, expanding: Bool, headerMinYInRow: CGFloat? = nil) {
        guard let scope, !scope.isEmpty else { return }
        lastFold = FoldEvent(
            scope: scope, part: part, expanding: expanding, token: (lastFold?.token ?? 0) &+ 1,
            headerMinYInRow: headerMinYInRow
        )
    }

    /// Long code blocks the reader saw stream (`HCCodeFold.fingerprint`), oldest first: once the
    /// reply settles they open expanded instead of collapsing under the reader's eyes.
    private var streamedLongCode: [Int] = []
    private var streamedLongCodeSet: Set<Int> = []
    nonisolated static let streamedLongCodeLimit = 64

    func noteStreamedLongCode(_ fingerprint: Int) {
        guard streamedLongCodeSet.insert(fingerprint).inserted else { return }
        streamedLongCode.append(fingerprint)
        if streamedLongCode.count > Self.streamedLongCodeLimit {
            streamedLongCodeSet.remove(streamedLongCode.removeFirst())
        }
    }

    /// Whether the long code block under `key` is expanded: its flag once the reader toggled it,
    /// else expanded when it is a block the reader watched stream. `fingerprint` is computed only
    /// when there is no flag and some block was watched.
    func isCodeExpanded(_ key: String, fingerprint: () -> Int?) -> Bool {
        if let existing = flags[key] { return existing.isOn }
        // Observed before any answer: the reader's first toggle creates the flag, and the list
        // and the block must re-render then, also when the answer came from the fingerprint.
        _ = generation.value
        if !streamedLongCodeSet.isEmpty, let print = fingerprint(), streamedLongCodeSet.contains(print) { return true }
        return isOn(key)
    }

    /// Stores a code block's state, also when it is "collapsed" and has no flag yet (a block that
    /// opened expanded because it streamed is collapsed by an explicit `false`).
    func setCode(_ key: String, _ expanded: Bool) {
        flag(key).isOn = expanded
    }

    /// Asks the code block under `key` to move VoiceOver focus to its fold control: toggling moves
    /// that control between the block's first and last chunk rows, and the old one goes away.
    @MainActor @Observable
    final class FoldFocus {
        var key: String?
    }

    let foldFocus = FoldFocus()

    func requestFoldFocus(_ key: String) { foldFocus.key = key }

    /// Shared horizontal scroll of one chunked code block, so its chunk rows (each with its own
    /// horizontal scroll view) move together and their lines stay aligned.
    @MainActor @Observable
    final class CodeScroll {
        var offset: CGFloat = 0
        /// Each chunk's own width, by chunk index.
        private(set) var widths: [Int: CGFloat] = [:]
        /// Widest chunk measured: every chunk takes this width, so all scroll equally far. It
        /// shrinks again when the widest chunk gets narrower (a smaller code font).
        private(set) var contentWidth: CGFloat = 0

        func report(width: CGFloat, chunk: Int) {
            guard let width = HCMarkdownTablePolicy.sanitizedWidth(width) else { return }
            guard abs((widths[chunk] ?? -1) - width) > 0.5 else { return }
            widths[chunk] = width
            let widest = widths.values.max() ?? 0
            if abs(widest - contentWidth) > 0.5 { contentWidth = widest }
        }
    }

    /// Least recently used first out: a long session never grows without bound, and the blocks on
    /// screen (read on every render) are never the ones dropped.
    private var codeScrolls: [String: (scroll: CodeScroll, used: Int)] = [:]
    private var codeScrollClock = 0

    func codeScroll(_ key: String) -> CodeScroll {
        codeScrollClock &+= 1
        if let existing = codeScrolls[key] {
            codeScrolls[key] = (existing.scroll, codeScrollClock)
            return existing.scroll
        }
        if codeScrolls.count >= Self.flagLimit {
            // Drop the least recently used quarter at once, so eviction stays amortized O(1).
            let stale = codeScrolls.sorted { $0.value.used < $1.value.used }.prefix(Self.flagLimit / 4)
            for (old, _) in stale { codeScrolls[old] = nil }
        }
        let created = CodeScroll()
        codeScrolls[key] = (created, codeScrollClock)
        return created
    }

    var codeScrollCount: Int { codeScrolls.count }

    /// Binding to the stored flag, or to `fallback` (the view's own `@State`) when the view is
    /// shown outside a chat list (share card, export, previews).
    static func binding(_ store: ChatRowUIStateStore?, scope: String?, part: String, fallback: Binding<Bool>) -> Binding<Bool> {
        guard let store, let scope, !scope.isEmpty else { return fallback }
        let k = key(scope: scope, part: part)
        // Resolved by key on every access, never a captured flag: a pruned (switched-off) entry
        // simply reads as off again, and the next toggle creates a fresh one.
        return Binding(get: { store.isOn(k) }, set: { store.set(k, $0) })
    }

    /// `binding` for a long code block's fold (`isCodeExpanded`, `setCode`).
    static func codeBinding(
        _ store: ChatRowUIStateStore?, scope: String?, part: String, fingerprint: @escaping () -> Int?, fallback: Binding<Bool>
    ) -> Binding<Bool> {
        guard let store, let scope, !scope.isEmpty else { return fallback }
        let k = key(scope: scope, part: part)
        return Binding(get: { store.isCodeExpanded(k, fingerprint: fingerprint) }, set: { store.setCode(k, $0) })
    }

    func choiceValue(_ key: String) -> String? {
        if let box = choices[key] { return box.value }
        _ = choiceGeneration.value
        return nil
    }

    func setChoiceValue(_ key: String, _ value: String?) {
        if let existing = choices[key] {
            existing.value = value
            return
        }
        guard let value else { return }
        if choices.count >= Self.flagLimit {
            choices = choices.filter { $0.value.value != nil }
            if choices.count >= Self.flagLimit { choices.removeAll(keepingCapacity: true) }
        }
        let created = ChoiceBox()
        created.value = value
        choices[key] = created
        choiceGeneration.value &+= 1
    }

    /// Raw-representable choice binding backed by list-scope storage, falling back to local `@State`.
    static func choiceBinding<Value: RawRepresentable & Sendable>(
        _ store: ChatRowUIStateStore?,
        scope: String?,
        part: String,
        default defaultValue: Value,
        fallback: Binding<Value>
    ) -> Binding<Value> where Value.RawValue == String {
        guard let store, let scope, !scope.isEmpty else { return fallback }
        let k = key(scope: scope, part: part)
        return Binding(
            get: { store.choiceValue(k).flatMap { Value(rawValue: $0) } ?? defaultValue },
            set: { store.setChoiceValue(k, $0 == defaultValue ? nil : $0.rawValue) }
        )
    }
}

extension EnvironmentValues {
    /// List-scope row UI state; nil outside the chat message list.
    @Entry var chatRowUIState: ChatRowUIStateStore? = nil
    /// Id of the message whose content is being rendered, scoping `chatRowUIState` keys.
    @Entry var chatRowStateScope: String? = nil
    /// Rows report a code block's place in them (`ChatRowCoordinateSpace`): set by the Mac table,
    /// whose rows are whole messages and land a fold on the block's header.
    @Entry var chatRowReportsCodeHeader = false
}

/// Coordinate space of one list row's content (the Mac table's `ChatTableCellRoot`).
enum ChatRowCoordinateSpace {
    static let name = "hc.chat-row"
}
