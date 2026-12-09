import Foundation
import Observation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession

struct DiagnosticsCloudSummaryStore {
    static let key = "happyclaw.diagnostics.latest_bundle.v1"
    let storage: any KeyValueCloudStoring

    func read() -> String? {
        guard storage.isAvailable else { return nil }
        _ = storage.synchronize()
        guard let data = storage.data(forKey: Self.key), !data.isEmpty else { return nil }
        return HCDiagnosticsLog.redactSecrets(String(decoding: data, as: UTF8.self))
    }

    func write(_ text: String) -> String? {
        guard storage.isAvailable else { return nil }
        let bounded = HCCrashDiagnosticsCenter.utf8Prefix(HCDiagnosticsLog.redactSecrets(text), maxBytes: 16_000)
        storage.set(Data(bounded.utf8), forKey: Self.key)
        _ = storage.synchronize()
        return bounded
    }
}

/// 本机诊断的快照和操作状态只存在于诊断屏幕；不读取服务器监控接口。
@MainActor
@Observable
final class LocalDiagnosticsScreenModel {
    private(set) var diagnostics: [HCDiagnosticEvent] = []
    private(set) var crashReports: [HCCrashReportRecord] = []
    private(set) var cloudSummary: String?
    private(set) var exportedBundleURL: URL?
    private(set) var isPreparingBundle = false
    private(set) var isUploadingBundle = false
    private(set) var isSyncingCloud = false

    @ObservationIgnored private let log: HCDiagnosticsLog
    @ObservationIgnored private let crashCenter: HCCrashDiagnosticsCenter
    @ObservationIgnored private var presentation = UUID()
    @ObservationIgnored private var reloadID = UUID()

    init(log: HCDiagnosticsLog = .shared, crashCenter: HCCrashDiagnosticsCenter = .shared) {
        self.log = log
        self.crashCenter = crashCenter
    }

    func resetScreen() {
        presentation = UUID()
        reloadID = UUID()
        diagnostics = []
        crashReports = []
        cloudSummary = nil
        exportedBundleURL = nil
        isPreparingBundle = false
        isUploadingBundle = false
        isSyncingCloud = false
    }

    func cloudSummaryStore(for scene: SceneSession) -> DiagnosticsCloudSummaryStore? {
        guard let account = scene.accountSession, account.taskScope.isActive, !account.isClosed,
              !account.isEphemeral, scene.store.iCloudSyncEnabled, scene.store.isCloudSyncAvailable else { return nil }
        return DiagnosticsCloudSummaryStore(storage: scene.environment.cloudStore)
    }

    func reload(cloud: DiagnosticsCloudSummaryStore? = nil) async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        reloadID = request
        diagnostics = log.snapshot(limit: 60)
        cloudSummary = cloud?.read()
        let center = crashCenter
        let reports = await OffMainWork.run(priority: .utility) { center.loadReports() }
        guard !Task.isCancelled, reloadID == request else { return }
        crashReports = reports
    }

    func clearCrashReports() {
        reloadID = UUID()
        crashCenter.clearReports()
        crashReports = []
    }

    func clearDiagnostics() {
        log.clear()
        diagnostics = []
    }

    func formattedDiagnostics() -> String {
        log.formattedReport()
    }

    func prepareExport(for scene: SceneSession) async {
        guard !isPreparingBundle else { return }
        let token = presentation
        let store = scene.store
        isPreparingBundle = true
        defer { if token == presentation { isPreparingBundle = false } }
        let center = crashCenter
        let host = URL(string: store.serverURLString)?.host
        let file = await OffMainWork.run(priority: .utility) {
            try? center.writeExportBundleFile(serverHost: host)
        }
        guard token == presentation, !Task.isCancelled, scene.store === store else { return }
        exportedBundleURL = file
        if file == nil { store.showToast("生成诊断包失败，请重试") }
    }

    func uploadToWorkspace(in scene: SceneSession) async {
        guard !isUploadingBundle, let account = scene.accountSession, account.taskScope.isActive,
              !account.isClosed, let workspace = scene.selectedWorkspaceJid else { return }
        let token = presentation
        let selectedSessionKey = scene.activeSessionKey
        let host = URL(string: account.serverURL)?.host
        let context = [
            "ConnectionMode": account.isEphemeral ? "Ephemeral" : "Live",
            "WebSocketConnected": account.store.wsConnected ? "true" : "false",
            "ActiveModel": scene.activeModelSummary.model,
        ]
        isUploadingBundle = true
        defer { if token == presentation { isUploadingBundle = false } }
        let center = crashCenter
        let text = await OffMainWork.run(priority: .utility) {
            center.buildDiagnosticBundleText(serverHost: host, extraContext: context)
        }
        // 文件必须发到用户点按钮时选中的窗口目标，不能回退到账号默认会话。
        guard token == presentation, account.taskScope.isActive, !account.isClosed,
              scene.accountSession === account, scene.selectedWorkspaceJid == workspace,
              scene.activeSessionKey == selectedSessionKey else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        await scene.uploadFileToActiveWorkspace(
            fileName: "happyclaw-diagnostics-\(stamp).txt", data: Data(text.utf8),
            mimeType: "text/plain", insertReference: false, sessionKey: selectedSessionKey ?? workspace
        )
    }

    func syncCloudSummary(for scene: SceneSession) async {
        guard !isSyncingCloud, let account = scene.accountSession, account.taskScope.isActive,
              !account.isClosed else { return }
        guard let cloud = cloudSummaryStore(for: scene) else {
            scene.store.showToast("当前未启用 iCloud 同步，请改用「导出分享」或「上传到工作区」")
            return
        }
        let token = presentation
        isSyncingCloud = true
        defer { if token == presentation { isSyncingCloud = false } }
        let center = crashCenter
        let host = URL(string: account.serverURL)?.host
        let text = await OffMainWork.run(priority: .utility) {
            center.buildDiagnosticBundleText(serverHost: host)
        }
        guard token == presentation, account.taskScope.isActive, !account.isClosed,
              scene.accountSession === account, cloudSummaryStore(for: scene) != nil,
              let summary = cloud.write(text) else { return }
        cloudSummary = summary
        scene.store.showToast("已同步脱敏诊断摘要至 iCloud（\(summary.utf8.count) 字节）")
    }
}
