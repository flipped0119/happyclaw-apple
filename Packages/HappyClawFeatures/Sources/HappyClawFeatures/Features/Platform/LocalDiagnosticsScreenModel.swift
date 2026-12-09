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

    typealias BundleTextBuilder = @MainActor (String?, [String: String]) async -> String

    @ObservationIgnored private let log: HCDiagnosticsLog
    @ObservationIgnored private let crashCenter: HCCrashDiagnosticsCenter
    @ObservationIgnored private let buildBundleText: BundleTextBuilder
    @ObservationIgnored private var presentation = UUID()
    @ObservationIgnored private var reloadID = UUID()

    init(
        log: HCDiagnosticsLog = .shared,
        crashCenter: HCCrashDiagnosticsCenter = .shared,
        buildBundleText: BundleTextBuilder? = nil
    ) {
        self.log = log
        self.crashCenter = crashCenter
        self.buildBundleText = buildBundleText ?? { host, context in
            await OffMainWork.run(priority: .utility) {
                crashCenter.buildDiagnosticBundleText(serverHost: host, extraContext: context)
            }
        }
    }

    /// 离开页面时清除快照。已确认的上传和云同步由发起账号持有，离页后仍可完成。
    func resetScreen() {
        presentation = UUID()
        reloadID = UUID()
        diagnostics = []
        crashReports = []
        cloudSummary = nil
        exportedBundleURL = nil
        isPreparingBundle = false
    }

    func cloudSummaryStore(for scene: SceneSession) -> DiagnosticsCloudSummaryStore? {
        let preferences = scene.environment.preferences
        guard let account = scene.accountSession, account.taskScope.isActive, !account.isClosed,
              !account.isEphemeral, preferences.iCloudSyncEnabled else { return nil }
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
        guard !isUploadingBundle, let account = scene.accountSession,
              account.taskScope.isActive, !account.isClosed, let workspace = scene.selectedWorkspaceJid else { return }
        let selectedSessionKey = scene.activeSessionKey
        let host = URL(string: account.serverURL)?.host
        let context = [
            "ConnectionMode": account.isEphemeral ? "Ephemeral" : "Live",
            "WebSocketConnected": account.store.wsConnected ? "true" : "false",
            "ActiveModel": scene.activeModelSummary.model,
        ]
        isUploadingBundle = true
        defer { isUploadingBundle = false }
        let upload = account.taskScope.spawn {
            let text = await self.buildBundleText(host, context)
            guard account.taskScope.isActive, !account.isClosed, scene.accountSession === account else { return }
            // 文件只能发到用户点按钮时选中的目标，不能回退到其他工作区或会话。
            guard scene.selectedWorkspaceJid == workspace, scene.activeSessionKey == selectedSessionKey else {
                account.store.showToast("未上传诊断包：工作区或会话已切换")
                return
            }
            let stamp = Int(Date().timeIntervalSince1970)
            await scene.uploadFileToActiveWorkspace(
                fileName: "happyclaw-diagnostics-\(stamp).txt", data: Data(text.utf8),
                mimeType: "text/plain", insertReference: false, sessionKey: selectedSessionKey ?? workspace
            )
        }
        await upload.value
    }

    func syncCloudSummary(for scene: SceneSession) async {
        guard !isSyncingCloud, let account = scene.accountSession,
              account.taskScope.isActive, !account.isClosed else { return }
        guard cloudSummaryStore(for: scene) != nil else {
            account.store.showToast("当前未启用 iCloud 同步，请改用「导出分享」或「上传到工作区」")
            return
        }
        let token = presentation
        let host = URL(string: account.serverURL)?.host
        isSyncingCloud = true
        defer { isSyncingCloud = false }
        let sync = account.taskScope.spawn {
            let text = await self.buildBundleText(host, [:])
            guard account.taskScope.isActive, !account.isClosed, scene.accountSession === account else { return }
            guard let cloud = self.cloudSummaryStore(for: scene), let summary = cloud.write(text) else {
                account.store.showToast("未同步诊断摘要：iCloud 同步已关闭或不可用")
                return
            }
            if token == self.presentation { self.cloudSummary = summary }
            account.store.showToast("已同步脱敏诊断摘要至 iCloud（\(summary.utf8.count) 字节）")
        }
        await sync.value
    }
}
