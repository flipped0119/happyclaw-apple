import HappyClawCore
import Observation
import SwiftUI

/// Height-affecting UI state of chat rows (folds, disclosures, source/preview toggles), kept at
/// list scope and keyed by message id. LazyVStack drops and rebuilds rows while scrolling; with
/// this state in row `@State` a rebuilt row came back collapsed and then changed height. Here a
/// rebuilt row reads its previous state on its first frame.
///
/// Each key has its own observable flag, so toggling one row re-evaluates only that row.
///
/// Conforms to `@Observable` solely to support KeyPath `@Bindable` subscript projections; all
/// internal dictionaries stay `@ObservationIgnored` so per-key `Flag`/`ChoiceBox` isolation holds.
@MainActor
@Observable
public final class ChatRowUIStateStore {
    @MainActor @Observable
    public final class Flag {
        public var isOn = false
    }

    /// Bumped when a flag is created, so a row that read a missing key (and saw `false`) is
    /// re-evaluated once that key comes into existence. Creation only happens on a user toggle.
    @MainActor @Observable
    public final class Generation {
        public var value = 0
    }

    @ObservationIgnored private var flags: [String: Flag] = [:]
    private let generation = Generation()

    public init() {}

    @MainActor @Observable
    public final class ChoiceBox {
        public var value: String?
    }

    @ObservationIgnored private var choices: [String: ChoiceBox] = [:]
    private let choiceGeneration = Generation()
    /// Flags kept before switched-off ones are dropped; a long session never grows without bound.
    public nonisolated static let flagLimit = 2_000

    public nonisolated static func key(scope: String, part: String) -> String { scope + "|" + part }

    public func flag(_ key: String) -> Flag {
        if let existing = flags[key] { return existing }
        if flags.count >= Self.flagLimit { prune() }
        let created = Flag()
        flags[key] = created
        generation.value &+= 1
        return created
    }

    /// Reads without creating an entry: rendering a row never fills the store, only toggling does.
    public func isOn(_ key: String) -> Bool {
        if let existing = flags[key] { return existing.isOn }
        _ = generation.value
        #if DEBUG
        // Perf runs of expanded huge code blocks (`--demo-expand-code`).
        if Self.expandsCodeByDefault, key.contains("|code:") { return true }
        #endif
        return false
    }

    #if DEBUG
    public nonisolated static let expandsCodeByDefault = ProcessInfo.processInfo.arguments.contains("--demo-expand-code")
    #endif

    /// Drops switched-off flags, except a code block's: a block that opens expanded by default
    /// (it streamed) and that the reader collapsed is kept collapsed by its explicit `false`. Only
    /// when those alone fill most of the store are they dropped too.
    private func prune() {
        flags = flags.filter { $0.value.isOn || Self.isCodeKey($0.key) }
        if flags.count >= Self.flagLimit * 3 / 4 { flags = flags.filter { $0.value.isOn } }
    }

    public nonisolated static func isCodeKey(_ key: String) -> Bool { key.contains("|code:") }

    public func set(_ key: String, _ value: Bool) {
        if !value, flags[key] == nil { return }
        flag(key).isOn = value
    }

    public var count: Int { flags.count }

    // MARK: Code block folds

    /// The last fold or unfold of a long code block, for the list to keep the block's header in
    /// place across the rows it inserts or removes (`ChatCollectionCodeFold`). Not observed: it is
    /// read with the flag change that follows it.
    public struct FoldEvent: Equatable {
        public let scope: String
        public let part: String
        public let expanding: Bool
        public let token: Int
        /// The block's top in its row (`ChatRowCoordinateSpace`), when the row reported it: the
        /// Mac table, whose rows are whole messages, lands the block's header with it.
        public var headerMinYInRow: CGFloat? = nil

        public init(scope: String, part: String, expanding: Bool, token: Int, headerMinYInRow: CGFloat? = nil) {
            self.scope = scope
            self.part = part
            self.expanding = expanding
            self.token = token
            self.headerMinYInRow = headerMinYInRow
        }
    }

    @ObservationIgnored public private(set) var lastFold: FoldEvent?

    /// Call just before flipping a code block's flag.
    public func noteFold(scope: String?, part: String, expanding: Bool, headerMinYInRow: CGFloat? = nil) {
        guard let scope, !scope.isEmpty else { return }
        lastFold = FoldEvent(
            scope: scope, part: part, expanding: expanding, token: (lastFold?.token ?? 0) &+ 1,
            headerMinYInRow: headerMinYInRow
        )
    }

    /// Long code blocks the reader saw stream (`HCCodeFold.fingerprint`), oldest first: once the
    /// reply settles they open expanded instead of collapsing under the reader's eyes.
    @ObservationIgnored private var streamedLongCode: [Int] = []
    @ObservationIgnored private var streamedLongCodeSet: Set<Int> = []
    public nonisolated static let streamedLongCodeLimit = 64

    public func noteStreamedLongCode(_ fingerprint: Int) {
        guard streamedLongCodeSet.insert(fingerprint).inserted else { return }
        streamedLongCode.append(fingerprint)
        if streamedLongCode.count > Self.streamedLongCodeLimit {
            streamedLongCodeSet.remove(streamedLongCode.removeFirst())
        }
    }

    /// Whether the long code block under `key` is expanded: its flag once the reader toggled it,
    /// else expanded when it is a block the reader watched stream. `fingerprint` is computed only
    /// when there is no flag and some block was watched.
    public func isCodeExpanded(_ key: String, fingerprint: () -> Int?) -> Bool {
        if let existing = flags[key] { return existing.isOn }
        // Observed before any answer: the reader's first toggle creates the flag, and the list
        // and the block must re-render then, also when the answer came from the fingerprint.
        _ = generation.value
        if !streamedLongCodeSet.isEmpty, let print = fingerprint(), streamedLongCodeSet.contains(print) { return true }
        return isOn(key)
    }

    /// Stores a code block's state, also when it is "collapsed" and has no flag yet (a block that
    /// opened expanded because it streamed is collapsed by an explicit `false`).
    public func setCode(_ key: String, _ expanded: Bool) {
        flag(key).isOn = expanded
    }

    /// Asks the code block under `key` to move VoiceOver focus to its fold control: toggling moves
    /// that control between the block's first and last chunk rows, and the old one goes away.
    @MainActor @Observable
    public final class FoldFocus {
        public var key: String?
    }

    public let foldFocus = FoldFocus()

    public func requestFoldFocus(_ key: String) { foldFocus.key = key }

    /// Shared horizontal scroll of one chunked code block, so its chunk rows (each with its own
    /// horizontal scroll view) move together and their lines stay aligned.
    @MainActor @Observable
    public final class CodeScroll {
        public var offset: CGFloat = 0
        /// Each chunk's own width, by chunk index.
        public private(set) var widths: [Int: CGFloat] = [:]
        /// Widest chunk measured: every chunk takes this width, so all scroll equally far. It
        /// shrinks again when the widest chunk gets narrower (a smaller code font).
        public private(set) var contentWidth: CGFloat = 0

        public func report(width: CGFloat, chunk: Int) {
            guard let width = HCMarkdownTablePolicy.sanitizedWidth(width) else { return }
            guard abs((widths[chunk] ?? -1) - width) > 0.5 else { return }
            widths[chunk] = width
            let widest = widths.values.max() ?? 0
            if abs(widest - contentWidth) > 0.5 { contentWidth = widest }
        }
    }

    /// Least recently used first out: a long session never grows without bound, and the blocks on
    /// screen (read on every render) are never the ones dropped.
    @ObservationIgnored private var codeScrolls: [String: (scroll: CodeScroll, used: Int)] = [:]
    @ObservationIgnored private var codeScrollClock = 0

    public func codeScroll(_ key: String) -> CodeScroll {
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

    public var codeScrollCount: Int { codeScrolls.count }

    /// KeyPath-compatible subscript for boolean row flags (resolved by key on every access so
    /// pruned switched-off entries read back as `false` and recreate cleanly on the next toggle).
    public subscript(flag key: String) -> Bool {
        get { isOn(key) }
        set { set(key, newValue) }
    }

    /// KeyPath-compatible subscript for long code-block fold state (`isCodeExpanded` / `setCode`).
    public subscript(codeExpanded key: String, fingerprint fingerprint: Int?) -> Bool {
        get { isCodeExpanded(key, fingerprint: { fingerprint }) }
        set { setCode(key, newValue) }
    }

    /// KeyPath-compatible subscript for raw choice values (`choiceValue` / `setChoiceValue`).
    public subscript(choiceRaw key: String) -> String? {
        get { choiceValue(key) }
        set { setChoiceValue(key, newValue) }
    }

    /// Binding to the stored flag, or to `fallback` (the view's own `@State`) when the view is
    /// shown outside a chat list (share card, export, previews).
    public static func binding(_ store: ChatRowUIStateStore?, scope: String?, part: String, fallback: Binding<Bool>) -> Binding<Bool> {
        guard let store, let scope, !scope.isEmpty else { return fallback }
        let k = key(scope: scope, part: part)
        // KeyPath binding through `@Bindable` avoids allocating closure bindings on every `body`.
        @Bindable var bindable = store
        return $bindable[flag: k]
    }

    /// `binding` for a long code block's fold (`isCodeExpanded`, `setCode`).
    public static func codeBinding(
        _ store: ChatRowUIStateStore?, scope: String?, part: String, fingerprint: @escaping () -> Int?, fallback: Binding<Bool>
    ) -> Binding<Bool> {
        guard let store, let scope, !scope.isEmpty else { return fallback }
        let k = key(scope: scope, part: part)
        let resolvedFingerprint = (store.flags[k] == nil && !store.streamedLongCodeSet.isEmpty) ? fingerprint() : nil
        @Bindable var bindable = store
        return $bindable[codeExpanded: k, fingerprint: resolvedFingerprint]
    }

    public func choiceValue(_ key: String) -> String? {
        if let box = choices[key] { return box.value }
        _ = choiceGeneration.value
        return nil
    }

    public func setChoiceValue(_ key: String, _ value: String?) {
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
    public static func choiceBinding<Value: RawRepresentable & Sendable>(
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
    @Entry public var chatRowUIState: ChatRowUIStateStore? = nil
    /// Id of the message whose content is being rendered, scoping `chatRowUIState` keys.
    @Entry public var chatRowStateScope: String? = nil
    /// Rows report a code block's place in them (`ChatRowCoordinateSpace`): set by the Mac table,
    /// whose rows are whole messages and land a fold on the block's header.
    @Entry public var chatRowReportsCodeHeader = false
}

/// Coordinate space of one list row's content (the Mac table's `ChatTableCellRoot`).
public enum ChatRowCoordinateSpace {
    public static let name = "hc.chat-row"
}
