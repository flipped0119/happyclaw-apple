import Foundation

/// What an empty conversation shows: the welcome hero, or, when the history load failed, a
/// failure state with retry (an empty list must not pose as a new conversation).
public enum ChatEmptySurface: Equatable, Sendable {
    case hero
    case loadFailed(String)

    public static func resolve(chatError: String?) -> ChatEmptySurface {
        guard let error = chatError?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty else { return .hero }
        return .loadFailed(error)
    }
}
