import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

private final class QACredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

private final class QAStoreProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, text) = QAStoreProtocol.handler?(request) ?? (500, "{}")
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// 2026-12-07 iOS QA 的回归测试；UI 文案与布局类问题由 ci/audit_regression_test.rb 扫源码覆盖。
@Suite("QA 2026-12-07", .serialized)
@MainActor
struct QA20261207Tests {
    private func makeStore() -> AppStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QAStoreProtocol.self]
        let defaults = UserDefaults(suiteName: "qa1207-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(
            keychain: QACredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: config),
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("qa1207-\(UUID())"),
            autoRestore: false, enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://a.example", username: "alice")
        store.currentUser = UserPublic(id: "alice", username: "alice")
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://a.example")!, sessionToken: "a", session: store.urlSession)
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:w"
        store.selectedSessionId = "s"
        return store
    }

    // #1：工作区文件浏览器取根目录时不能覆盖检查器当前目录的列表。
    @Test func browsingRootDoesNotReplaceInspectorDirectoryListing() async throws {
        let store = makeStore()
        let docs = [WorkspaceFileEntry(name: "apps.md", path: "docs/apps.md", type: "file")]
        store.filesByWorkspace["web:w"] = docs
        store.currentFilesSubpathByWorkspace["web:w"] = "docs"
        QAStoreProtocol.handler = { _ in (200, #"{"files":[{"name":"README.md","path":"README.md","type":"file"}]}"#) }
        defer { QAStoreProtocol.handler = nil }

        let result = await store.fetchWorkspaceFilesList(workspaceJid: "web:w", sessionId: "s")
        let root = try result.get()
        #expect(root.map(\.path) == ["README.md"])
        #expect(store.filesByWorkspace["web:w"] == docs)
        #expect(store.currentFilesSubpathByWorkspace["web:w"] == "docs")
    }

    // #1：筛选只比较文件名；清空筛选还是当前目录的全部文件。
    @Test func inspectorFilterMatchesNamesAndClearsToCurrentDirectory() {
        let files = [
            WorkspaceFileEntry(name: "apps", path: "docs/apps", type: "directory"),
            WorkspaceFileEntry(name: "readme.md", path: "docs/readme.md", type: "file"),
        ]
        #expect(InspectorFileFilter.apply("APP", to: files).map(\.name) == ["apps"])
        #expect(InspectorFileFilter.apply("docs", to: files).isEmpty)
        #expect(InspectorFileFilter.apply("  ", to: files) == files)
    }

    // #18：@ 文件引用没有候选时说清原因。
    @Test func fileAutocompleteEmptyMessages() {
        #expect(ComposerAutocompleteOverlay.fileEmptyMessage(query: "zzz", isLoading: false) == "没有匹配「zzz」的文件")
        #expect(ComposerAutocompleteOverlay.fileEmptyMessage(query: "", isLoading: false) == "工作区根目录还没有可引用的文件")
        #expect(ComposerAutocompleteOverlay.fileEmptyMessage(query: "zzz", isLoading: true) == "正在加载工作区文件…")
    }

    // #19：会话名称超过 40 字时给出明确提示，重命名输入直接截到上限。
    @Test func sessionNameLimitExplainsOverflow() {
        let long = String(repeating: "会", count: 43)
        #expect(SessionNameLimit.overLimitMessage(for: String(repeating: "会", count: 40)) == nil)
        #expect(SessionNameLimit.overLimitMessage(for: long) == "会话名称最多 40 字，当前 43 字，请删掉 3 字")
        #expect(SessionNameLimit.clamped(long).count == 40)
        #expect(SessionNameLimit.counter(for: "abc") == "3/40 字")
    }

    // #20：服务端未配置转写时，入口显示已降级以及实际改用的引擎。
    @Test func voiceEngineAvailabilityReportsDegradation() {
        #expect(HCVoiceEngineAvailability.evaluate(engine: .serverAuto, serverConfigured: true) == .ready)
        #expect(HCVoiceEngineAvailability.evaluate(engine: .appleSystem, serverConfigured: false) == .ready)
        let apple = HCVoiceEngineAvailability.evaluate(engine: .serverAuto, serverConfigured: false)
        #expect(apple == .degraded(fallback: .appleSystem))
        #expect(apple.badgeText == "已降级")
        #expect(apple.detail == "服务端未配置语音转写，当前改用Apple 系统听写")
    }
}
