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

    // #6/#7/#8/#21：日期由选择器给出，本地先校验范围，与服务端规则一致。
    @Test func usageDateRangeValidatesOrderAndLength() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let sameYearEnd = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 31)))
        let tooLong = try #require(calendar.date(from: DateComponents(year: 2027, month: 1, day: 1)))
        #expect(UsageDateRange.validationError(from: start, to: sameYearEnd, calendar: calendar) == nil)
        #expect(UsageDateRange.validationError(from: start, to: tooLong, calendar: calendar) == "日期范围不能超过 365 天")
        #expect(UsageDateRange.validationError(from: sameYearEnd, to: start, calendar: calendar) == "开始日期不能晚于结束日期")
        #expect(UsageDateRange.string(from: start, calendar: calendar) == "2026-01-01")
    }

    // #14/#15/#16：推理等级用中文，模型从连接里选，Skill/MCP 从目录里勾选。
    @Test func agentEditorChoicesUseLocalizedLabelsAndCatalogs() throws {
        #expect(AgentEditorChoices.effortLabel("inherit") == "跟随默认")
        #expect(AgentEditorChoices.effortLabel("high") == "高")

        let context = try JSONDecoder().decode(HCJSON.self, from: Data(#"""
        {"model_configs":[{"id":"c1","models":[{"id":"m1","displayName":"Model One"},{"id":"m1"},{"id":"m2"}]}]}
        """#.utf8))
        let models = AgentEditorChoices.models(forConnection: "c1", context: context)
        #expect(models.map(\.id) == ["m1", "m2"])
        #expect(models.first?.label == "Model One（m1）")
        #expect(AgentEditorChoices.models(forConnection: nil, context: context).isEmpty)

        let skills = AgentEditorChoices.skillOptions([
            SkillItem(id: "mine", name: "mine"),
            SkillItem(id: "builtin", name: "builtin", source: "builtin"),
        ])
        #expect(skills.map(\.id) == ["mine"])

        let mcp = AgentEditorChoices.mcpOptions([
            McpServerItem(id: "fs", name: "Files", sourceKey: "system:fs"),
            McpServerItem(id: "notes", name: "Notes"),
        ])
        #expect(mcp.map(\.id) == ["system:fs", "user:notes"])

        let rows = AgentEditorChoices.rows(options: mcp, selected: ["user:gone"])
        #expect(rows.last?.detail == "已不可用")
        #expect(AgentEditorChoices.toggled("a", on: true, in: ["b"]) == ["b", "a"])
        #expect(AgentEditorChoices.toggled("b", on: false, in: ["b", "a"]) == ["a"])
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
        #expect(HCVoiceEngineAvailability.evaluate(engine: .serverAuto, serverConfigured: true, offlineModelInstalled: nil) == .ready)
        #expect(HCVoiceEngineAvailability.evaluate(engine: .appleSystem, serverConfigured: false, offlineModelInstalled: nil) == .ready)
        let offline = HCVoiceEngineAvailability.evaluate(engine: .serverAuto, serverConfigured: false, offlineModelInstalled: true)
        #expect(offline.badgeText == "已降级")
        #expect(offline.detail == "服务端未配置语音转写，当前改用端侧离线模型")
        let apple = HCVoiceEngineAvailability.evaluate(engine: .serverAuto, serverConfigured: false, offlineModelInstalled: false)
        #expect(apple.detail == "服务端未配置语音转写，当前改用Apple 系统听写")
    }
}
