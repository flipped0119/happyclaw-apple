public enum HCComposerKeyboardShortcutPolicy {
    public enum Key: Equatable, Sendable {
        case commandReturn, commandShiftReturn, tab, escape
    }

    public enum Action: Equatable, Sendable {
        case ignore, send, sendSteer, applyCompletion, dismissCompletion, clearReplyQuote, stopStreaming
    }

    public struct Context: Equatable, Sendable {
        public var hasMarkedText: Bool
        public var canSend: Bool
        public var isSending: Bool
        public var isStreaming: Bool
        public var isStopping: Bool
        public var showsAutocompleteOverlay: Bool
        public var canApplyCompletion: Bool
        public var hasReplyQuote: Bool
        public var escapeStopsStreaming: Bool

        public init(
            hasMarkedText: Bool = false,
            canSend: Bool = false,
            isSending: Bool = false,
            isStreaming: Bool = false,
            isStopping: Bool = false,
            showsAutocompleteOverlay: Bool = false,
            canApplyCompletion: Bool = false,
            hasReplyQuote: Bool = false,
            escapeStopsStreaming: Bool = true
        ) {
            self.hasMarkedText = hasMarkedText
            self.canSend = canSend
            self.isSending = isSending
            self.isStreaming = isStreaming
            self.isStopping = isStopping
            self.showsAutocompleteOverlay = showsAutocompleteOverlay
            self.canApplyCompletion = canApplyCompletion
            self.hasReplyQuote = hasReplyQuote
            self.escapeStopsStreaming = escapeStopsStreaming
        }
    }

    public static func resolve(key: Key, context: Context) -> Action {
        guard !context.hasMarkedText else { return .ignore }
        switch key {
        case .commandReturn:
            return context.canSend && !context.isSending ? .send : .ignore
        case .commandShiftReturn:
            guard context.canSend && !context.isSending else { return .ignore }
            return context.isStreaming ? .sendSteer : .send
        case .tab:
            return context.canApplyCompletion ? .applyCompletion : .ignore
        case .escape:
            if context.showsAutocompleteOverlay { return .dismissCompletion }
            if context.hasReplyQuote { return .clearReplyQuote }
            if context.escapeStopsStreaming && context.isStreaming && !context.isStopping { return .stopStreaming }
            return .ignore
        }
    }
}
