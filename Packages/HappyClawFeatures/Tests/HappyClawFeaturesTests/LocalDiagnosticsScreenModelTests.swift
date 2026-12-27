import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawKit
import Testing
@testable import HappyClawFeatures
import HappyClawFeatureSupport

private struct DiagnosticsFixtureCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

@Suite("本机诊断屏幕", .timeLimit(.minutes(1)))
@MainActor
struct LocalDiagnosticsScreenModelTests {
    @Test("诊断快照按需读取，离开页面清除状态，清空操作作用于本机存储")
    func localDiagnosticsAreLazyAndClearedOnExit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hc-diagnostics-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = HCDiagnosticsLog(logDirectory: directory.appendingPathComponent("logs"))
        let center = HCCrashDiagnosticsCenter(baseDirectory: directory.appendingPathComponent("crashes"))
        log.record(category: .http, level: .info, title: "本地请求夹具")
        let report = HCCrashReportRecord(source: "fixture", appVersion: "1", osVersion: "test", summary: "测试崩溃", detail: "无敏感内容")
        center.saveRecord(report)
        let cloud = DiagnosticsCloudSummaryStore(storage: InMemoryKeyValueCloudStore())
        _ = cloud.write("跨设备夹具摘要")
        let model = LocalDiagnosticsScreenModel(log: log, crashCenter: center)
        #expect(model.diagnostics.isEmpty)
        #expect(model.crashReports.isEmpty)
        #expect(model.cloudSummary == nil)

        await model.reload(cloud: cloud)
        #expect(model.diagnostics.map(\.title) == ["本地请求夹具"])
        #expect(model.crashReports.map(\.id) == [report.id])
        #expect(model.cloudSummary == "跨设备夹具摘要")
        #expect(model.formattedDiagnostics().contains("本地请求夹具"))

        model.resetScreen()
        #expect(model.diagnostics.isEmpty)
        #expect(model.crashReports.isEmpty)
        #expect(model.cloudSummary == nil)
        await model.reload()
        #expect(model.crashReports.map(\.id) == [report.id])
        #expect(model.cloudSummary == nil)

        model.clearDiagnostics()
        model.clearCrashReports()
        await model.reload()
        #expect(model.diagnostics.isEmpty)
        #expect(model.crashReports.isEmpty)
    }

    @Test("卡顿报告：读取、导出为可分享文件、清空；离页时清除")
    func hangReportsLoadExportAndClear() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hc-hangs-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HCPerformanceReportStore(directory: directory)
        let center = HCCrashDiagnosticsCenter(baseDirectory: directory.appendingPathComponent("crashes"), performanceStore: store)
        let watchdog = HCHangWatchdog(store: store)
        store.append(HCPerformanceReport(source: .watchdog, durationMs: 640, appVersion: "1 (229)", osVersion: "27",
                                         summary: "主线程无响应 640ms · list.snapshot_apply", mainThreadStack: ["HappyClaw +0x10 apply"]))
        let model = LocalDiagnosticsScreenModel(log: HCDiagnosticsLog(logDirectory: directory.appendingPathComponent("logs")),
                                                crashCenter: center, watchdog: watchdog)
        #expect(model.performanceReports.isEmpty)

        await model.reload()
        #expect(model.performanceReports.map(\.durationMs) == [640])
        #expect(model.sessionHangTotals.count == 0)

        await model.prepareHangReport(appVersion: "1 (229)")
        let url = try #require(model.hangReportURL)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("App 1 (229)"))
        #expect(text.contains("640ms"))
        #expect(text.contains("HappyClaw +0x10 apply"))

        model.resetScreen()
        #expect(model.performanceReports.isEmpty)
        #expect(model.hangReportURL == nil)

        await model.reload()
        model.clearPerformanceReports()
        #expect(model.performanceReports.isEmpty)
        store.flush()
        #expect(HCPerformanceReportStore(directory: directory).load().isEmpty)
    }

    @Test("用户发起的诊断写入离页后继续，账号或目标失效时取消",
          arguments: [false, true], [false, true])
    func diagnosticsWriteSurvivesScreenExit(upload: Bool, invalidateTarget: Bool) async throws {
        let suite = "hc-diagnostics-write-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(true, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let cloud = InMemoryKeyValueCloudStore()
        let uploads = LockedBox<[String]>([])
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            guard request.httpMethod == "POST" else { return (200, #"{"files":[]}"#) }
            #expect(request.url?.path.removingPercentEncoding == "/api/groups/web:diagnostics/files")
            let components = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            let target = components?.queryItems?.first(where: { $0.name == "agentId" })?.value
            uploads.withLock { $0.append(target ?? "缺少会话") }
            return (200, #"{"files":["diagnostics.txt"]}"#)
        }
        let env = AppEnvironment(
            keychain: DiagnosticsFixtureCredentials(), userDefaults: defaults, cloudStore: cloud,
            httpTransport: transport, stateCacheDirectory: directory, autoRestore: false,
            enableWebSocket: false, registerAsActive: false, wireSystemServices: false
        )
        let url = try #require(URL(string: "https://claw.example.com"))
        let (_, account) = env.replaceSession(serverURL: url.absoluteString, username: "fixture")
        if upload { account.store.apiClient = account.store.makeAPIClient(baseURL: url, sessionToken: "fixture") }
        let scene = env.makeSceneSession()
        scene.selectedWorkspaceJid = "web:diagnostics"
        scene.selectedSessionId = "origin"
        let model = LocalDiagnosticsScreenModel(buildBundleText: { _, _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            return "脱敏诊断测试摘要"
        })
        let action = Task {
            if upload { await model.uploadToWorkspace(in: scene) }
            else { await model.syncCloudSummary(for: scene) }
        }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        model.resetScreen()
        #expect(upload ? model.isUploadingBundle : model.isSyncingCloud)

        if upload && invalidateTarget { scene.selectedSessionId = "changed" }
        let close = !upload && invalidateTarget ? env.closeCurrentSession(reason: .cancelled) : nil
        release.continuation.finish()
        await action.value
        await close?.value

        #expect(!model.isUploadingBundle && !model.isSyncingCloud)
        #expect(model.cloudSummary == nil) // 不回填已经关闭的页面快照。
        let saved = DiagnosticsCloudSummaryStore(storage: cloud).read()
        if upload {
            #expect(saved == nil)
            #expect(uploads.value == (invalidateTarget ? [] : ["origin"]))
            #expect(account.store.platformToast?.contains(invalidateTarget ? "未上传诊断包" : "已上传") == true)
        } else {
            #expect(uploads.value.isEmpty)
            #expect(saved == (invalidateTarget ? nil : "脱敏诊断测试摘要"))
            if !invalidateTarget { #expect(account.store.platformToast?.contains("已同步脱敏诊断摘要") == true) }
        }
        await env.closeCurrentSession(reason: .cancelled)?.value
    }
}
