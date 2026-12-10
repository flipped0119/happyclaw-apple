import Foundation

extension AppStore {
    /// A send was queued behind a run this client has not seen start: remember the run id the
    /// server returned so a later 「引导运行」 can name it.
    ///
    /// The id is only a hint for steer: the server resolves the current run itself, and a
    /// session between turns has none (the steer then makes the input the next turn). It is
    /// kept apart from `activeRunIdBySessionKey` on purpose: the run may already have finished
    /// (its `run_finished` can arrive before the HTTP response), so it must never start a spinner.
    func adoptQueuedRunId(chatJid key: String, runId: String?) {
        guard let runId, !runId.isEmpty else { return }
        sharedData.steerHintRunIdBySessionKey[key] = runId
    }

    /// Run id to send with a steer: the run this client saw start, else the queued-send hint.
    func steerRunIdHint(for key: String) -> String? {
        activeRunIdBySessionKey[key] ?? sharedData.steerHintRunIdBySessionKey[key]
    }
}
