import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawKit
import Testing
@testable import HappyClawFeatures

@Suite("本机诊断屏幕")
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
}
