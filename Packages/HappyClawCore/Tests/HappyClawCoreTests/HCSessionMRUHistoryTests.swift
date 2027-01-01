import Testing
import HappyClawCore

@Suite("HCSessionMRUHistory (FLP-500)")
struct HCSessionMRUHistoryTests {
    @Test func deduplicatesMovesToTopAndIgnoresEmptyIdentifiers() {
        var history = HCSessionMRUHistory()
        let emptyWs = history.record(workspaceJid: "", sessionId: "s1")
        let emptySid = history.record(workspaceJid: "ws:a", sessionId: "")
        let blankWs = history.record(workspaceJid: "   ", sessionId: "s1")
        let blankSid = history.record(workspaceJid: "ws:a", sessionId: "\n\t")
        #expect(!emptyWs)
        #expect(!emptySid)
        #expect(!blankWs)
        #expect(!blankSid)
        #expect(history.entries.isEmpty)

        let addedA1 = history.record(workspaceJid: "ws:a", sessionId: "s1")
        let addedB2 = history.record(workspaceJid: "ws:b", sessionId: "s2")
        let addedA3 = history.record(workspaceJid: "ws:a", sessionId: "s3")
        // Recording the already-top session is a no-op.
        let duplicateTop = history.record(workspaceJid: "ws:a", sessionId: "s3")
        #expect(addedA1 && addedB2 && addedA3)
        #expect(!duplicateTop)

        // Recording an older session promotes it to index 0 without duplicating.
        let promotedA1 = history.record(workspaceJid: "ws:a", sessionId: "s1")
        #expect(promotedA1)
        #expect(history.entries == [
            HCSessionReference(workspaceJid: "ws:a", sessionId: "s1"),
            HCSessionReference(workspaceJid: "ws:a", sessionId: "s3"),
            HCSessionReference(workspaceJid: "ws:b", sessionId: "s2"),
        ])
    }

    @Test func enforcesTwentyEntryCapAndEvictsOldest() {
        var history = HCSessionMRUHistory()
        #expect(history.maxEntries == 20)
        for index in 1...25 {
            history.record(workspaceJid: "ws:\(index % 3)", sessionId: "s\(index)")
        }
        #expect(history.entries.count == 20)
        #expect(history.entries.first == HCSessionReference(workspaceJid: "ws:\(25 % 3)", sessionId: "s25"))
        #expect(history.entries.last == HCSessionReference(workspaceJid: "ws:\(6 % 3)", sessionId: "s6"))
        #expect(!history.entries.contains(HCSessionReference(workspaceJid: "ws:1", sessionId: "s1")))
        #expect(!history.entries.contains(HCSessionReference(workspaceJid: "ws:2", sessionId: "s5")))
    }

    @Test func supportsRoundTripToggleAcrossWorkspacesAndSkipsDeletedSessions() {
        var history = HCSessionMRUHistory()
        let refA = HCSessionReference(workspaceJid: "ws:alpha", sessionId: "main")
        let refB = HCSessionReference(workspaceJid: "ws:beta", sessionId: "deploy")
        let refC = HCSessionReference(workspaceJid: "ws:gamma", sessionId: "review")

        history.record(workspaceJid: refC.workspaceJid, sessionId: refC.sessionId)
        history.record(workspaceJid: refA.workspaceJid, sessionId: refA.sessionId)
        history.record(workspaceJid: refB.workspaceJid, sessionId: refB.sessionId)

        // B -> A
        #expect(history.previousSession(excludingCurrent: refB) == refA)
        history.record(workspaceJid: refA.workspaceJid, sessionId: refA.sessionId)

        // A -> B
        #expect(history.previousSession(excludingCurrent: refA) == refB)
        history.record(workspaceJid: refB.workspaceJid, sessionId: refB.sessionId)

        // B -> A again
        #expect(history.previousSession(excludingCurrent: refB) == refA)

        // If A was deleted on the server, previousSession skips A and falls back to C.
        let validSet: Set<HCSessionReference> = [refB, refC]
        #expect(history.previousSession(excludingCurrent: refB) { validSet.contains($0) } == refC)

        // Recent list respects limit, excludes current, and skips invalid entries.
        let recent = history.recentSessions(excludingCurrent: refB, limit: 5) { validSet.contains($0) }
        #expect(recent == [refC])
        #expect(history.recentSessions(excludingCurrent: refB, limit: 0).isEmpty)
    }

    @Test func removesSessionsWorkspacesAndPrunesInvalidEntries() {
        let a1 = HCSessionReference(workspaceJid: "ws:a", sessionId: "1")
        let a2 = HCSessionReference(workspaceJid: "ws:a", sessionId: "2")
        let b1 = HCSessionReference(workspaceJid: "ws:b", sessionId: "1")
        var history = HCSessionMRUHistory(entries: [a1, a2, b1, a1])
        #expect(history.entries == [a1, a2, b1])

        let removedA2 = history.remove(workspaceJid: "ws:a", sessionId: "2")
        #expect(removedA2)
        #expect(history.entries == [a1, b1])

        let removedWs = history.removeWorkspace("ws:a")
        #expect(removedWs)
        #expect(history.entries == [b1])

        let pruned = history.prune { _ in false }
        #expect(pruned)
        #expect(history.entries.isEmpty)
    }
}
