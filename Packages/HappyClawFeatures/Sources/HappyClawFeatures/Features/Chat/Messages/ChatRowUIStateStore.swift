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

    private var flags: [String: Flag] = [:]
    /// Flags kept before switched-off ones are dropped; a long session never grows without bound.
    nonisolated static let flagLimit = 2_000

    nonisolated static func key(scope: String, part: String) -> String { scope + "|" + part }

    func flag(_ key: String) -> Flag {
        if let existing = flags[key] { return existing }
        if flags.count >= Self.flagLimit { flags = flags.filter { $0.value.isOn } }
        let created = Flag()
        flags[key] = created
        return created
    }

    func isOn(_ key: String) -> Bool { flags[key]?.isOn ?? false }

    func set(_ key: String, _ value: Bool) {
        if !value, flags[key] == nil { return }
        flag(key).isOn = value
    }

    var count: Int { flags.count }

    /// Binding to the stored flag, or to `fallback` (the view's own `@State`) when the view is
    /// shown outside a chat list (share card, export, previews).
    static func binding(_ store: ChatRowUIStateStore?, scope: String?, part: String, fallback: Binding<Bool>) -> Binding<Bool> {
        guard let store, let scope, !scope.isEmpty else { return fallback }
        let flag = store.flag(key(scope: scope, part: part))
        return Binding(get: { flag.isOn }, set: { flag.isOn = $0 })
    }
}

extension EnvironmentValues {
    /// List-scope row UI state; nil outside the chat message list.
    @Entry var chatRowUIState: ChatRowUIStateStore? = nil
    /// Id of the message whose content is being rendered, scoping `chatRowUIState` keys.
    @Entry var chatRowStateScope: String? = nil
}
