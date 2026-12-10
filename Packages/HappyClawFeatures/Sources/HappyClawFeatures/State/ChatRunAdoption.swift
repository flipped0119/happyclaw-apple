import Foundation

extension AppStore {
    /// A send was queued behind a run this client has not seen start: adopt the run id the
    /// server returned so a later 「引导运行」 can name it.
    ///
    /// The id is only a hint for steer: the server resolves the current run itself, and a
    /// session between turns has none (the steer then makes the input the next turn).
    func adoptQueuedRunId(chatJid key: String, runId: String?) {
        guard activeRunIdBySessionKey[key] == nil, let runId, !runId.isEmpty else { return }
        startRun(chatJid: key, runId: runId)
    }
}
