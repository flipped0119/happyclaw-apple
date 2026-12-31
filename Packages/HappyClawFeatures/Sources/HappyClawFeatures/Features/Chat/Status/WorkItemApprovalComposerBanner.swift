import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Compact approval card pinned directly above `GlassChatComposer` whenever the active session or
/// workspace has an open `needsApproval` `WorkItem` (Alma `6d726b29` parity).
///
/// Leaf-view isolation: reads `workItemsStore` strictly inside this view's `body` so
/// `ChatFeatureView.body` never subscribes to the full `workItems` collection.
struct WorkItemApprovalComposerBanner: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    let horizontalPadding: CGFloat

    @State private var pendingConfirmation: PendingAction?
    @State private var detailItem: WorkItem?

    private var prefersDetailPush: Bool {
        #if canImport(UIKit)
        horizontalSizeClass == .regular
        #else
        false
        #endif
    }

    private struct PendingAction: Identifiable, Equatable {
        let item: WorkItem
        let approve: Bool
        var id: String { "\(item.id):\(approve)" }
    }

    var body: some View {
        let account = scene.accountSession
        let workItemsStore = account?.workItemsStore
        let workspaceJid = scene.selectedWorkspaceJid
        let workspaceItems = workspaceJid.flatMap { workItemsStore?.itemsByWorkspace[$0] } ?? []
        let candidates = WorkItemApprovalBannerPolicy.candidates(
            needsMeItems: workItemsStore?.needsMeItems ?? [],
            workspaceItems: workspaceItems,
            activeWorkspaceJid: workspaceJid,
            activeSessionId: scene.selectedSessionId
        )
        let candidateIDs = candidates.map(\.item.id)

        // Stable outer container ensures `.sheet`, `.confirmationDialog`, and `.onChange` remain
        // mounted even when the last pending approval resolves, preventing forcible sheet teardown
        // or stale dialog resurrection on future items.
        VStack(spacing: 0) {
            if let top = candidates.first {
                bannerCard(
                    top: top,
                    extraCount: max(0, candidates.count - 1),
                    isBusy: workItemsStore?.busyItemIDs.contains(top.item.id) ?? true
                )
            }
        }
        .animation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion), value: candidates.first?.item.id)
        .onChange(of: scene.activeSessionKey) { _, _ in
            pendingConfirmation = nil
        }
        .onChange(of: candidateIDs) { _, ids in
            if let pending = pendingConfirmation, !ids.contains(pending.item.id) {
                pendingConfirmation = nil
            }
        }
        .confirmationDialog(
            pendingConfirmation?.approve == true
                ? "批准工作项「\(pendingConfirmation?.item.title ?? "")」？"
                : "停止工作项「\(pendingConfirmation?.item.title ?? "")」？",
            isPresented: Binding(
                get: { pendingConfirmation != nil },
                set: { if !$0 { pendingConfirmation = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pending = pendingConfirmation {
                Button(
                    pending.approve ? "批准并继续执行" : "确认停止",
                    role: pending.approve ? nil : .destructive
                ) {
                    pendingConfirmation = nil
                    Task {
                        await Self.executeAction(pending.item, approve: pending.approve, account: account)
                    }
                }
            }
            Button("取消", role: .cancel) { pendingConfirmation = nil }
        } message: {
            Text(
                pendingConfirmation?.approve == true
                    ? "批准后，智能体将获得此工作项的继续执行与写入权限。"
                    : "将中止该工作项的后续执行并标记为已停止。"
            )
        }
        .sheet(item: $detailItem) { selected in
            NavigationStack {
                WorkItemDetailView(original: selected, onSelectSession: { detailItem = nil })
                    .toolbar {
                        HCSheetClose(doneOnMac: true) { detailItem = nil }
                    }
            }
            .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 560, minHeight: 440, idealHeight: 600)
        }
    }

    private func bannerCard(
        top: WorkItemApprovalBannerPolicy.Candidate,
        extraCount: Int,
        isBusy: Bool
    ) -> some View {
        let item = top.item
        let presentation = WorkItemPolicy.presentation(for: item)
        let originLabel = WorkItemApprovalBannerPolicy.originLabel(for: item, scope: top.scope)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .hcFont(.caption, weight: .semibold)
                    .foregroundStyle(palette.warning)
                    .accessibilityHidden(true)

                HCStatusBadge("待批准", tone: .warning, showDot: true)
                    .fixedSize()

                Text(originLabel)
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(palette.surface))
                    .lineLimit(1)

                if extraCount > 0 {
                    Text("+\(extraCount)")
                        .hcFont(.micro, weight: .semibold)
                        .monospacedDigit()
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(palette.warning.opacity(0.14)))
                        .accessibilityLabel("另有 \(extraCount) 项待批准")
                }

                Spacer(minLength: 4)

                Button {
                    HCHaptics.light()
                    if prefersDetailPush {
                        scene.pushRegularChatWorkItemDetail(id: item.id)
                    } else {
                        detailItem = item
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text("详情")
                            .hcFont(.caption, weight: .semibold)
                        Image(systemName: "chevron.right")
                            .hcFont(.micro, weight: .semibold)
                    }
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 6)
                    .frame(minHeight: HCComposerHitTarget.minimum)
                    .contentShape(Rectangle())
                }
                .padding(.vertical, -8)
                .buttonStyle(.plain)
                .accessibilityLabel("查看工作项「\(item.title)」详情")
                .accessibilityIdentifier("work-item-approval-detail-button")
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .hcFont(.meta, weight: .semibold)
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if let preview = presentation.previewText, !preview.isEmpty {
                    Text(preview)
                        .hcFont(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }

            HStack(spacing: 8) {
                Button {
                    HCHaptics.medium()
                    pendingConfirmation = PendingAction(item: item, approve: true)
                } label: {
                    HStack(spacing: 5) {
                        if isBusy {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .hcFont(.caption, weight: .semibold)
                        }
                        Text(isBusy ? "处理中…" : "批准")
                            .hcFont(.caption, weight: .semibold)
                    }
                    .frame(maxWidth: .infinity, minHeight: HCComposerHitTarget.minimum)
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)
                .controlSize(.small)
                .disabled(isBusy)
                .accessibilityLabel("批准工作项「\(item.title)」")
                .accessibilityIdentifier("work-item-approval-approve-button")

                Button(role: .destructive) {
                    HCHaptics.medium()
                    pendingConfirmation = PendingAction(item: item, approve: false)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.circle")
                            .hcFont(.caption, weight: .semibold)
                        Text("停止")
                            .hcFont(.caption, weight: .semibold)
                    }
                    .frame(maxWidth: .infinity, minHeight: HCComposerHitTarget.minimum)
                }
                .buttonStyle(.bordered)
                .tint(palette.danger)
                .controlSize(.small)
                .disabled(isBusy)
                .accessibilityLabel("停止工作项「\(item.title)」")
                .accessibilityIdentifier("work-item-approval-stop-button")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .hcPaperCard(cornerRadius: 14)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.warning.opacity(palette.isDark ? 0.45 : 0.35), lineWidth: 1)
        )
        .frame(maxWidth: HCReadingColumnPolicy.composerMaxWidth(isMac: HCReadingColumnPolicy.isMacPlatform))
        .padding(.horizontal, horizontalPadding)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("work-item-approval-composer-banner")
    }

    @MainActor
    private static func executeAction(_ item: WorkItem, approve: Bool, account: AccountSession?) async {
        guard let account, !account.isClosed else { return }
        let outcome = await account.actOnWorkItem(item, approve: approve)
        guard !account.isClosed else { return }
        switch outcome {
        case .succeeded:
            HCHaptics.success()
            account.store.showToast(approve ? "已批准工作项" : "已停止工作项")
        case .busy:
            account.store.showToast("该工作项正在处理其他请求，请稍后再试")
        case let .failed(message):
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = approve ? "批准失败" : "停止失败"
            account.store.showToast(detail.isEmpty ? "\(prefix)，请稍后重试" : "\(prefix)：\(detail)")
        case .notSent:
            break
        }
    }
}

/// Sheet wrapper presenting `WorkItemDetailView` from a work-item identifier (e.g. from an APNs
/// notification fallback or `happyclaw://work-item?id=...` deep link).
/// Never fabricates synthetic approval controls before the real item is fetched from the server.
struct WorkItemDetailSheetByID: View {
    @Environment(SceneSession.self) private var scene
    let workItemID: String
    let onDismiss: () -> Void
    @State private var loadSettledWithoutItem = false
    @State private var retriedAfterBusy = false

    var body: some View {
        let account = scene.accountSession
        let isBusy = account?.workItemsStore.busyItemIDs.contains(workItemID) ?? false
        NavigationStack {
            Group {
                if let account, !account.isClosed {
                    if let loaded = account.workItemsStore.item(id: workItemID) {
                        WorkItemDetailView(original: loaded, onSelectSession: onDismiss)
                    } else if let error = account.workItemsStore.detailErrors[workItemID] {
                        retryPlaceholder(account: account, isBusy: isBusy, message: error)
                    } else if loadSettledWithoutItem && !isBusy {
                        retryPlaceholder(account: account, isBusy: false, message: "暂未能加载该工作项，请点击重新加载。")
                    } else {
                        ProgressView("正在加载工作项…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .navigationTitle("工作项详情")
                    }
                } else {
                    ContentUnavailableView("当前账号已退出", systemImage: "checklist")
                        .navigationTitle("工作项详情")
                }
            }
            .toolbar {
                HCSheetClose(doneOnMac: true) { onDismiss() }
            }
        }
        .task(id: workItemID) {
            loadSettledWithoutItem = false
            retriedAfterBusy = false
            await fetchIfNeeded(account: account)
        }
        .onChange(of: isBusy) { wasBusy, nowBusy in
            // If an initial load hit `.busy` from a competing request that then ended without
            // populating the item, retry once automatically and otherwise surface the retry UI.
            guard wasBusy, !nowBusy, let account, !account.isClosed,
                  account.workItemsStore.item(id: workItemID) == nil,
                  account.workItemsStore.detailErrors[workItemID] == nil else { return }
            if !retriedAfterBusy {
                retriedAfterBusy = true
                Task { await fetchIfNeeded(account: account) }
            } else {
                loadSettledWithoutItem = true
            }
        }
        .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 560, minHeight: 440, idealHeight: 600)
    }

    @ViewBuilder
    private func retryPlaceholder(account: AccountSession, isBusy: Bool, message: String) -> some View {
        ContentUnavailableView {
            Label("无法加载工作项", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("重新加载") {
                loadSettledWithoutItem = false
                Task { await fetchIfNeeded(account: account) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isBusy)
        }
        .navigationTitle("工作项详情")
    }

    private func fetchIfNeeded(account: AccountSession?) async {
        guard let account, !account.isClosed, account.workItemsStore.item(id: workItemID) == nil else { return }
        let outcome = await account.loadWorkItem(id: workItemID)
        guard !account.isClosed, account.workItemsStore.item(id: workItemID) == nil else { return }
        switch outcome {
        case .busy:
            // If the competing request already cleared between SwiftUI renders (so `onChange(of: isBusy)`
            // will never observe a `true -> false` edge), retry once immediately or surface retry UI.
            if !account.workItemsStore.busyItemIDs.contains(workItemID) {
                if !retriedAfterBusy {
                    retriedAfterBusy = true
                    await fetchIfNeeded(account: account)
                } else {
                    loadSettledWithoutItem = true
                }
            }
        case .succeeded, .notSent, .failed:
            loadSettledWithoutItem = true
        }
    }
}

/// Identifiable wrapper for `SceneSession.presentedWorkItemDetailID` sheets.
struct HCWorkItemSheetTarget: Identifiable, Equatable {
    let id: String
}
