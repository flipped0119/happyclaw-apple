import Testing
@testable import HappyClawCore

@Suite("HCChatPlacementRuns")
struct ChatPlacementRunsTests {
    @Test("An explicit scroll intent stops a restore in flight")
    func explicitIntentCancelsRestore() {
        var runs = HCChatPlacementRuns()
        let restore = runs.begin(.anchor)
        #expect(runs.isRestoringAnchor)

        // "Jump to bottom" while the restore is still retrying.
        runs.cancel()
        #expect(!runs.isCurrent(restore), "the restore's next retry must see itself as stale")
        #expect(!runs.isRestoringAnchor, "bottom geometry may re-arm following again")

        // The restore task's clean-up runs afterwards and must not resurrect anything.
        runs.finish(restore)
        #expect(runs.current == nil)
    }

    @Test("A newer placement supersedes the old one, and the old clean-up leaves it alone")
    func newerRunSupersedesOlder() {
        var runs = HCChatPlacementRuns()
        let restore = runs.begin(.anchor)
        let bottom = runs.begin(.bottom)
        #expect(!runs.isCurrent(restore))
        #expect(runs.isCurrent(bottom))
        #expect(!runs.isRestoringAnchor)
        #expect(runs.isSettlingToBottom)

        runs.finish(restore)
        #expect(runs.isCurrent(bottom), "a stale run's defer must not clear the current run")
        #expect(runs.isSettlingToBottom)

        runs.finish(bottom)
        #expect(runs.current == nil)
        #expect(!runs.isSettlingToBottom)
    }

    @Test("Restarting a restore for the same anchor still invalidates the first attempt")
    func tokensAreUniquePerRun() {
        var runs = HCChatPlacementRuns()
        let first = runs.begin(.anchor)
        let second = runs.begin(.anchor)
        #expect(first != second)
        #expect(!runs.isCurrent(first))
        runs.finish(first)
        #expect(runs.isRestoringAnchor)
    }

    @Test("Events are ignored until the session-change handler adopts the new session")
    func sessionEventsWaitForAdoption() {
        var runs = HCChatPlacementRuns()
        runs.adoptSession("web:a#agent:1")
        let restore = runs.begin(.anchor)
        #expect(runs.acceptsEvents(forActiveSession: "web:a#agent:1"))

        // The store switched to B; its placement trigger fires before the view's session handler.
        #expect(!runs.acceptsEvents(forActiveSession: "web:a#agent:2"))

        runs.adoptSession("web:a#agent:2")
        #expect(!runs.isCurrent(restore), "a restore for the session being left must stop")
        #expect(runs.acceptsEvents(forActiveSession: "web:a#agent:2"))
        #expect(!runs.acceptsEvents(forActiveSession: "web:a#agent:1"))
    }

    @Test("Adopting the same session again still stops the run in flight")
    func readoptingCancels() {
        var runs = HCChatPlacementRuns()
        runs.adoptSession(nil)
        #expect(runs.acceptsEvents(forActiveSession: nil))
        let bottom = runs.begin(.bottom)
        runs.adoptSession(nil)
        #expect(!runs.isCurrent(bottom))
    }
}
