import Foundation
import HappyClawSession
import Testing

@MainActor
struct EventRouterAccountUserIdTests {
    @Test func accountUserIdPersistsAcrossReopenAndCanBeCleared() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice")
        let store = try LocalStore.open(account: account, rootDirectory: root)
        defer { try? store.close() }
        let router = EventRouter()
        await router.attach(localStore: store)
        #expect(try await store.reader.fetchAccountUserId() == nil)
        try await router.commitAccountUserId("first")
        #expect(try await store.reader.fetchAccountUserId() == "first")
        try await router.commitAccountUserId("second")
        await router.stop()
        try store.close()

        let reopened = try LocalStore.open(account: account, rootDirectory: root)
        defer { try? reopened.close() }
        let nextRouter = EventRouter()
        await nextRouter.attach(localStore: reopened)
        #expect(try await reopened.reader.fetchAccountUserId() == "second")
        try await nextRouter.commitAccountUserId(nil)
        #expect(try await reopened.reader.fetchAccountUserId() == nil)
        try await nextRouter.commitAccountUserId("third")
        try await nextRouter.commitAccountUserId("")
        #expect(try await reopened.reader.fetchAccountUserId() == nil)
        await nextRouter.stop()
    }

    @Test func attachedRouterPropagatesWriteFailure() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice")
        let store = try LocalStore.openInMemory(account: account)
        let router = EventRouter(localStore: store)
        try store.close()
        await #expect(throws: LocalStoreError.storeClosed) {
            try await router.commitAccountUserId("first")
        }
        await router.stop()
    }

    @Test func detachedAndStoppedRoutersLeaveMetadataUnchanged() async throws {
        let account = try AccountIdentityKey(serverURL: "https://claw.example", userId: "alice")
        let store = try LocalStore.openInMemory(account: account)
        defer { try? store.close() }
        let router = EventRouter(localStore: store)
        try await router.commitAccountUserId("current")
        await router.drainPendingWrites()
        router.resetForAccountUserChange(temporaryStore: nil)
        try await router.commitAccountUserId("detached")
        #expect(try await store.reader.fetchAccountUserId() == "current")
        await router.attach(localStore: store)
        await router.stop()
        try await router.commitAccountUserId(nil)
        #expect(try await store.reader.fetchAccountUserId() == "current")
    }
}
