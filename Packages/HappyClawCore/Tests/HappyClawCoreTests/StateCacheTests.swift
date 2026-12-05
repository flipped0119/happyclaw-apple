import Foundation
import Testing
@testable import HappyClawCore

@Suite("HCStateCache & HCCoalescedRefresh")
struct StateCacheTests {
    @Test("HCStateCache round-trips snapshots and clears cleanly on sign-out")
    func stateCacheRoundTripAndClear() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-state-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        struct Sample: Codable, Equatable, Sendable {
            let names: [String]
        }

        let initial = Sample(names: ["Home", "HappyClaw"])
        HCStateCache.saveSync("workspaces", value: initial, in: dir)
        let loaded = HCStateCache.load("workspaces", as: Sample.self, in: dir)
        #expect(loaded == initial)

        HCStateCache.clearAll(in: dir)
        #expect(HCStateCache.load("workspaces", as: Sample.self, in: dir) == nil)
    }

    @Test("HCCoalescedRefresh deduplicates concurrent refreshes and respects TTL")
    @MainActor
    func coalescedRefreshDeduplicatesAndRespectsTTL() async {
        final class Box { var count = 0 }
        let coalescer = HCCoalescedRefresh()
        let box = Box()

        let t1 = Task { @MainActor in
            await coalescer.run(key: "agents", ttl: 60) {
                box.count += 1
                try? await Task.sleep(for: .milliseconds(30))
                return true
            }
        }
        let t2 = Task { @MainActor in
            await coalescer.run(key: "agents", ttl: 60) {
                box.count += 1
                return true
            }
        }
        await t1.value
        await t2.value
        #expect(box.count == 1)

        // Fresh within TTL -> skipped
        await coalescer.run(key: "agents", ttl: 60) {
            box.count += 1
            return true
        }
        #expect(box.count == 1)

        // Forced refresh bypasses TTL
        await coalescer.run(key: "agents", ttl: 60, force: true) {
            box.count += 1
            return true
        }
        #expect(box.count == 2)
    }
}
