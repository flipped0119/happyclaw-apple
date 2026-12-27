import Foundation
import Observation
import Testing
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

extension BackgroundTasksStoreAndDockTests {
    @Test("AccountSession.closeAndWait cancels stalled background-tasks GET immediately and URLError.cancelled maps to .cancelled")
    func accountCloseCancelsStalledBackgroundTaskFetchAndMapsURLErrorCancelled() async throws {
        let suite = "hc-bg-cancel-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)

        let started = AsyncStream.makeStream(of: Void.self)
        let sawCancel = LockedBox<Bool>(false)
        defer { started.continuation.finish() }

        let transport = StubHTTPTransport()
        transport.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/output") {
                throw URLError(.cancelled)
            }
            if path.hasSuffix("/background-tasks") {
                // Verify Cache-Control: no-cache bypassed HappyClawAPIClient.inFlightGets
                #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
                started.continuation.yield(())
                try await withTaskCancellationHandler {
                    for await _ in AsyncStream<Void>.makeStream().stream { break }
                } onCancel: {
                    sawCancel.value = true
                }
                throw URLError(.cancelled)
            }
            let url = try #require(request.url)
            let http = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
            return (Data("{}".utf8), http)
        }

        let env = AppEnvironment(
            keychain: BgTasksTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: directory,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let url = try #require(URL(string: "https://hc.example"))
        let (_, account) = env.replaceSession(serverURL: url.absoluteString, username: "admin")
        account.store.apiClient = account.store.makeAPIClient(baseURL: url, sessionToken: "tok", enableResponseCache: false)

        // URLError(.cancelled) maps cleanly to .cancelled, never .failed
        let cancelledOutput = await account.fetchBackgroundTaskOutput(
            workspaceJid: "web:home",
            sessionId: "main",
            taskId: "t-1"
        )
        #expect(cancelledOutput == .cancelled)

        // Spawn a stalled background-tasks fetch inside account.taskScope (just like SceneSession.selectSession)
        account.taskScope.spawn { [weak account] in
            await account?.loadBackgroundTasksIfStale(workspaceJid: "web:home", sessionId: "main")
        }
        for await _ in started.stream { break }

        // closeAndWait must cancel the underlying transport request and complete promptly without hanging
        await account.closeAndWait(reason: .signOut())
        #expect(sawCancel.value == true)
        #expect(account.taskScope.activeTaskCount == 0)

        // Standalone store: URLError(.cancelled) must not taint lastReadFailed
        let standalone = BackgroundTasksStore()
        standalone.markSocketConnected(resuming: false)
        standalone.applySocketUpdate(workspaceJid: "web:home", sessionId: "main", tasks: [makeTask(id: "live-1")])
        await standalone.loadIfStale(workspaceJid: "web:home", sessionId: "main", force: true) { _, _ in
            throw URLError(.cancelled)
        }
        #expect(standalone.shouldFetchOnOpen(sessionKey: "web:home#agent:main") == false)
    }

    @Test("deleting or clearing a session removes/clears its cached background tasks and dismisses matching sheet")
    func sessionDeleteAndClearEvictBackgroundTasks() async throws {
        let suite = "hc-bg-evict-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)

        let transport = StubHTTPTransport()
        let resetStatus = LockedBox<Int>(500)
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/reset-session") == true {
                let code = resetStatus.value
                return (code, code == 200 ? #"{"success":true}"# : #"{"error":"reset failed"}"#)
            }
            return (200, #"{"success":true}"#)
        }
        let env = AppEnvironment(
            keychain: BgTasksTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: directory,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let url = try #require(URL(string: "https://hc.example"))
        let (_, account) = env.replaceSession(serverURL: url.absoluteString, username: "admin")
        account.store.apiClient = account.store.makeAPIClient(baseURL: url, sessionToken: "tok", enableResponseCache: false)
        account.store.workspaces = [
            WorkspaceGroup(jid: "web:home", name: "Home", folder: "home", isHome: true, isMyHome: true),
            WorkspaceGroup(jid: "web:temp", name: "Temp", folder: "temp"),
        ]
        defer { _ = account.close(reason: .signOut()) }

        let scene = env.makeSceneSession()
        let keyA = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "sess-a")
        let keyB = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "sess-b")
        let keyTemp = SessionAddress.runtimeJid(workspaceJid: "web:temp", sessionId: "main")
        account.backgroundTasksStore.applySocketUpdate(workspaceJid: "web:home", sessionId: "sess-a", tasks: [makeTask(id: "t-a")])
        account.backgroundTasksStore.applySocketUpdate(workspaceJid: "web:home", sessionId: "sess-b", tasks: [makeTask(id: "t-b")])
        account.backgroundTasksStore.applySocketUpdate(workspaceJid: "web:temp", sessionId: "main", tasks: [makeTask(id: "t-temp")])
        scene.backgroundTasksSheet = BackgroundTasksSheetRequest(workspaceJid: "web:home", sessionId: "sess-a")

        await env.handleDeletedSession(workspaceJid: "web:home", sessionId: "sess-a")
        #expect(account.backgroundTasksStore.tasks(for: keyA).isEmpty)
        #expect(scene.backgroundTasksSheet == nil)
        #expect(account.backgroundTasksStore.tasks(for: keyB).map(\.id) == ["t-b"])

        // Failed resetSession (HTTP 500) must preserve cached background tasks
        await scene.clearActiveHistory(sessionKey: keyB)
        #expect(account.backgroundTasksStore.tasks(for: keyB).map(\.id) == ["t-b"])

        // Successful resetSession (HTTP 200) clears cached background tasks
        resetStatus.value = 200
        await scene.clearActiveHistory(sessionKey: keyB)
        #expect(account.backgroundTasksStore.tasks(for: keyB).isEmpty)

        // Deleting a workspace evicts all its sessions and dismisses matching sheets
        scene.backgroundTasksSheet = BackgroundTasksSheetRequest(workspaceJid: "web:temp", sessionId: "main")
        await account.store.deleteWorkspace(jid: "web:temp")
        #expect(account.backgroundTasksStore.tasks(for: keyTemp).isEmpty)
        #expect(scene.backgroundTasksSheet == nil)
    }

    @Test("cancelling caller Task aborts orphaned fetch immediately while keeping shared fetch alive for remaining waiter")
    func callerCancellationOrphanedAndSharedWaiters() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)

        // Case 1: Single caller cancels -> returns immediately and cancels transport
        let started1 = AsyncStream.makeStream(of: Void.self)
        let sawCancel1 = LockedBox<Bool>(false)
        defer { started1.continuation.finish() }

        let singleCaller = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "orphan") { _, _ in
                started1.continuation.yield(())
                try await withTaskCancellationHandler {
                    for await _ in AsyncStream<Void>.makeStream().stream { break }
                } onCancel: {
                    sawCancel1.value = true
                }
                throw CancellationError()
            }
        }
        for await _ in started1.stream { break }
        singleCaller.cancel()
        await singleCaller.value
        #expect(sawCancel1.value == true)

        // Case 2: Two waiters share one fetch; cancelling waiter 1 returns waiter 1 without cancelling waiter 2
        let started2 = AsyncStream.makeStream(of: Void.self)
        let release2 = AsyncStream.makeStream(of: Void.self)
        let sawCancel2 = LockedBox<Bool>(false)
        defer {
            started2.continuation.finish()
            release2.continuation.finish()
        }

        let sharedFetcher: BackgroundTasksStore.TasksFetcher = { _, _ in
            started2.continuation.yield(())
            try await withTaskCancellationHandler {
                for await _ in release2.stream { break }
            } onCancel: {
                sawCancel2.value = true
            }
            return BackgroundTasksListOutcome(tasks: [
                SessionBackgroundTask(id: "shared-ok", taskType: "local_bash", title: "ok", status: .running, startedAt: 100, updatedAt: 200, hasOutputFile: false),
            ])
        }

        let waiter1 = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "shared", fetcher: sharedFetcher)
        }
        for await _ in started2.stream { break }
        let waiter2 = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "shared", fetcher: sharedFetcher)
        }
        await Task.yield()

        waiter1.cancel()
        await waiter1.value
        #expect(sawCancel2.value == false)

        release2.continuation.yield(())
        await waiter2.value
        #expect(store.tasks(for: "web:home#agent:shared").map(\.id) == ["shared-ok"])
    }

    @Test("removeSession during an in-flight fetch never poisons completedFetchSeq for future force:true fetches")
    func removeSessionDuringInFlightDoesNotPoisonFutureForceFetch() async {
        let store = BackgroundTasksStore()
        store.markSocketConnected(resuming: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "reused")

        let started = AsyncStream.makeStream(of: Void.self)
        defer { started.continuation.finish() }
        let calls = LockedBox<Int>(0)

        let first = Task { @MainActor in
            await store.loadIfStale(workspaceJid: "web:home", sessionId: "reused") { _, _ in
                calls.withLock { $0 += 1 }
                started.continuation.yield(())
                for await _ in AsyncStream<Void>.makeStream().stream { break }
                return BackgroundTasksListOutcome(tasks: [])
            }
        }
        for await _ in started.stream { break }

        // Evict while first GET is in flight
        store.removeSession(sessionKey: key)
        await first.value
        // Allow cancelled task's defer to settle on MainActor
        await Task.yield()

        // Subsequent force:true on the recreated session key MUST execute a real fetch
        await store.loadIfStale(workspaceJid: "web:home", sessionId: "reused", force: true) { _, _ in
            calls.withLock { $0 += 1 }
            return BackgroundTasksListOutcome(tasks: [
                SessionBackgroundTask(id: "recreated-1", taskType: "local_bash", title: "fresh", status: .running, startedAt: 200, updatedAt: 300, hasOutputFile: false),
            ])
        }
        #expect(calls.value == 2)
        #expect(store.tasks(for: key).map(\.id) == ["recreated-1"])
    }
}
