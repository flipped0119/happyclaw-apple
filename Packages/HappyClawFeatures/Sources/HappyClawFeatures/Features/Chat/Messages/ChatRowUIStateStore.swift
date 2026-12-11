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
    /// Flags kept before switched-off ones are dropped; a long session never grows without bound.
    nonisolated static let flagLimit = 2_000

    nonisolated static func key(scope: String, part: String) -> String { scope + "|" + part }

    func flag(_ key: String) -> Flag {
        if let existing = flags[key] { return existing }
        if flags.count >= Self.flagLimit { flags = flags.filter { $0.value.isOn } }
        let created = Flag()
        flags[key] = created
        generation.value &+= 1
        return created
    }

    /// Reads without creating an entry: rendering a row never fills the store, only toggling does.
    func isOn(_ key: String) -> Bool {
        if let existing = flags[key] { return existing.isOn }
        _ = generation.value
        return false
    }

    func set(_ key: String, _ value: Bool) {
        if !value, flags[key] == nil { return }
        flag(key).isOn = value
    }

    var count: Int { flags.count }

    /// Binding to the stored flag, or to `fallback` (the view's own `@State`) when the view is
    /// shown outside a chat list (share card, export, previews).
    static func binding(_ store: ChatRowUIStateStore?, scope: String?, part: String, fallback: Binding<Bool>) -> Binding<Bool> {
        guard let store, let scope, !scope.isEmpty else { return fallback }
        let k = key(scope: scope, part: part)
        // Resolved by key on every access, never a captured flag: a pruned (switched-off) entry
        // simply reads as off again, and the next toggle creates a fresh one.
        return Binding(get: { store.isOn(k) }, set: { store.set(k, $0) })
    }
}

extension EnvironmentValues {
    /// List-scope row UI state; nil outside the chat message list.
    @Entry var chatRowUIState: ChatRowUIStateStore? = nil
    /// Id of the message whose content is being rendered, scoping `chatRowUIState` keys.
    @Entry var chatRowStateScope: String? = nil
}
