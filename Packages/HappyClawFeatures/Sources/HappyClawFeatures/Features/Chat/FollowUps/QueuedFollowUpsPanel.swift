import PhotosUI
import HappyClawChatUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit


// MARK: - Compact Single-Line Queued Follow-Ups Presentation Policy (FLP-498)

enum HCQueuedFollowUpsPresentationPolicy {
    /// Queued follow-ups default to a single-line ~32pt bar on all form factors; tapping expands
    /// full steer/edit/reorder/delete controls.
    static let defaultExpanded = false
    static let collapsedBarHeight: CGFloat = 32

    static func isExpanded(userToggledFromDefault: Bool) -> Bool {
        userToggledFromDefault != defaultExpanded
    }

    static func countLabel(count: Int) -> String {
        "\(count) 条排队"
    }

    static func compactSummary(for items: [QueuedFollowUp]) -> String? {
        guard let first = items.first else { return nil }
        let singleLine = first.content
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !singleLine.isEmpty {
            return singleLine
        }
        let imageCount = first.attachments?.filter(\.isImage).count ?? 0
        if imageCount > 0 {
            return imageCount == 1 ? "[图片]" : "[\(imageCount) 张图片]"
        }
        return nil
    }
}

// MARK: - Fused Queued Follow-Ups Panel (Compact Single-Line Default Inside Top of Composer)

struct QueuedFollowUpsPanel: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hcSidebarTransientState) private var shellTransientState
    let items: [QueuedFollowUp]
    let isKeyboardActive: Bool

    @State private var fallbackUserToggledFromDefault = false
    @State private var fallbackExpandedIds: Set<String> = []
    @State private var fallbackEditingId: String?
    @State private var fallbackEditingDraft = ""
    @State private var fallbackEditingSessionKey: String?

    private var editingSessionKey: String? {
        get { shellTransientState?.queuedFollowUpEditingSessionKey ?? fallbackEditingSessionKey }
        nonmutating set {
            if let shellTransientState {
                shellTransientState.queuedFollowUpEditingSessionKey = newValue
            } else {
                fallbackEditingSessionKey = newValue
            }
        }
    }

    /// Reuses `HCSidebarTransientState.queuedFollowUpsCollapsed` (which initializes/resets to `false`)
    /// to store whether the user manually toggled away from the default collapsed state without
    /// modifying `DuoHingeObserverAndBookHost.swift`.
    private var userToggledFromDefault: Bool {
        get { shellTransientState?.queuedFollowUpsCollapsed ?? fallbackUserToggledFromDefault }
        nonmutating set {
            if let shellTransientState {
                shellTransientState.queuedFollowUpsCollapsed = newValue
            } else {
                fallbackUserToggledFromDefault = newValue
            }
        }
    }

    private var isExpanded: Bool {
        HCQueuedFollowUpsPresentationPolicy.isExpanded(userToggledFromDefault: userToggledFromDefault)
    }

    private var expandedIds: Set<String> {
        get { shellTransientState?.queuedFollowUpsExpandedIds ?? fallbackExpandedIds }
        nonmutating set {
            if let shellTransientState {
                shellTransientState.queuedFollowUpsExpandedIds = newValue
            } else {
                fallbackExpandedIds = newValue
            }
        }
    }

    private var editingId: String? {
        get { shellTransientState?.queuedFollowUpEditingId ?? fallbackEditingId }
        nonmutating set {
            if let shellTransientState {
                shellTransientState.queuedFollowUpEditingId = newValue
            } else {
                fallbackEditingId = newValue
            }
        }
    }

    private var editingDraft: String {
        get { shellTransientState?.queuedFollowUpEditingDraft ?? fallbackEditingDraft }
        nonmutating set {
            if let shellTransientState {
                shellTransientState.queuedFollowUpEditingDraft = newValue
            } else {
                fallbackEditingDraft = newValue
            }
        }
    }

    private var editingDraftBinding: Binding<String> {
        Binding(
            get: { editingDraft },
            set: { editingDraft = $0 }
        )
    }

    private var hasExpandedOrEditingItem: Bool {
        let activeEditingValid = editingId.map { id in
            (editingSessionKey == nil || editingSessionKey == scene.activeSessionKey)
                && items.contains(where: { $0.id == id })
        } ?? false
        return activeEditingValid || items.contains(where: { expandedIds.contains($0.id) })
    }

    var body: some View {
        let sizing = HCComposerLayoutPolicy.queuedListSizing(
            itemCount: items.count,
            isKeyboardActive: isKeyboardActive,
            hasExpandedOrEditingItem: hasExpandedOrEditingItem
        )
        let summary = HCQueuedFollowUpsPresentationPolicy.compactSummary(for: items)

        VStack(alignment: .leading, spacing: 0) {
            // Compact ~32pt single-line header: `≡ N 条排队 · <摘要>  展开 v`
            Button {
                HCHaptics.selection()
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                    userToggledFromDefault.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "text.line.last.and.arrowtriangle.forward")
                        .hcScaledFont(size: 11, weight: .semibold)
                        .foregroundStyle(palette.accent)
                        .accessibilityHidden(true)

                    Text(HCQueuedFollowUpsPresentationPolicy.countLabel(count: items.count))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if !isExpanded, let summary {
                        Text("· \(summary)")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 3) {
                        Text(isExpanded ? "收起" : "展开")
                            .font(.caption2.weight(.medium))
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .hcScaledFont(size: 9, weight: .semibold)
                    }
                    .foregroundStyle(palette.textMuted)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.leading, HCComposerMetrics.contentInset)
                .padding(.trailing, 14)
                .frame(minHeight: HCComposerHitTarget.minimum)
                .contentShape(Rectangle())
            }
            .padding(.vertical, -6)
            .buttonStyle(.plain)
            .accessibilityLabel(
                summary.map { "\(HCQueuedFollowUpsPresentationPolicy.countLabel(count: items.count))，\($0)" }
                    ?? HCQueuedFollowUpsPresentationPolicy.countLabel(count: items.count)
            )
            .accessibilityHint(isExpanded ? "轻点收起排队列表" : "轻点展开排队操作")
            .accessibilityIdentifier("chat-queued-followups-toggle")

            if isExpanded {
                if sizing.usesScrollView, let fixedHeight = sizing.fixedHeight {
                    ScrollView {
                        queuedRowsStack
                            .padding(.vertical, 2)
                    }
                    .frame(height: fixedHeight)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                } else {
                    queuedRowsStack
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.isDark ? Color.white.opacity(0.03) : palette.surface.opacity(0.40))
        .onChange(of: items.map(\.id), initial: true) { _, ids in
            reconcileEditingState(validIds: ids, activeSessionKey: scene.activeSessionKey)
        }
        .onChange(of: scene.activeSessionKey, initial: true) { _, activeSessionKey in
            reconcileEditingState(validIds: items.map(\.id), activeSessionKey: activeSessionKey)
        }
    }

    private func reconcileEditingState(validIds: [String], activeSessionKey: String?) {
        let wrongSession = editingSessionKey != nil && editingSessionKey != activeSessionKey
        let missingItem = editingId.map { !validIds.contains($0) } ?? false
        if wrongSession || missingItem {
            editingId = nil
            editingDraft = ""
            editingSessionKey = nil
        }
    }

    private var queuedRowsStack: some View {
        VStack(spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                queuedRow(index: index, item: item)
            }
        }
    }

    @ViewBuilder
    private func queuedRow(index: Int, item: QueuedFollowUp) -> some View {
        let isActing = store.actingFollowUpIds.contains(item.id)
        let isPromoting = item.deliveryStatus == "promoting"
        let isEditing = editingId == item.id
        let isExpanded = expandedIds.contains(item.id)
        // Captured when the row renders, so an action acts on the session whose queue it showed.
        let rowSessionKey = scene.activeSessionKey

        VStack(alignment: .leading, spacing: 6) {
            // The badge sits on the first text baseline of the message (or the edit field's first line),
            // so it lines up whether the text is one line centred in the 44pt tap row, two lines, or
            // expanded. Only the badge and text share that baseline; the trailing pill/menu keep their
            // top alignment so rows do not grow. Top alignment alone pinned the badge above the text.
            HStack(alignment: .top, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // Numbered index badge
                    Text("\(index + 1)")
                        .hcScaledFont(size: 11, weight: .bold, design: .monospaced)
                        .foregroundStyle(palette.accent)
                        .frame(width: 20, height: 20)
                        .background(
                            Circle().fill(palette.accent.opacity(palette.isDark ? 0.22 : 0.14))
                        )
                        // A vertical TextField need not export a text baseline, so while editing the
                        // badge is pinned by its top edge to the field's first line instead.
                        .alignmentGuide(.firstTextBaseline) { d in
                            isEditing ? d[VerticalAlignment.top] : d[.firstTextBaseline]
                        }

                    if isEditing {
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("编辑排队消息…", text: editingDraftBinding, axis: .vertical)
                                .disabled(isActing)
                                .font(.subheadline)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1 ... 5)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(palette.elevated)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(palette.accent.opacity(0.55), lineWidth: 1)
                                        )
                                )

                            HStack(spacing: 8) {
                                Spacer()
                                Button("取消") {
                                    editingId = nil
                                    editingDraft = ""
                                    editingSessionKey = nil
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
                                .tint(palette.textSecondary)

                                Button("保存") {
                                    let nextText = editingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard !nextText.isEmpty else { return }
                                    let originScope = store.taskScope
                                    let originAccountID = scene.accountSession?.id
                                    Task {
                                        let saved = await scene.actOnFollowUp(
                                            messageId: item.id,
                                            action: .edit,
                                            content: nextText,
                                            sessionKey: rowSessionKey
                                        )
                                        // Only close this row's editor: another row may have started editing meanwhile.
                                        if saved {
                                            if editingId == item.id {
                                                editingId = nil
                                                editingDraft = ""
                                                editingSessionKey = nil
                                            }
                                        } else if originScope.isActive,
                                                  scene.accountSession?.id == originAccountID,
                                                  let targetKey = rowSessionKey,
                                                  scene.activeSessionKey != targetKey || editingId != item.id {
                                            scene.recoverUnsentMessageToDraft(sessionKey: targetKey, text: nextText)
                                        }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
                                .tint(palette.accent)
                                .disabled(editingDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isActing)
                            }
                        }
                        // Field top + its 7pt vertical padding = top of the first typed line.
                        .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.top] + 7 }
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            if !item.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button {
                                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                        if isExpanded { expandedIds.remove(item.id) } else { expandedIds.insert(item.id) }
                                    }
                                } label: {
                                    Text(item.content)
                                    .font(.subheadline)
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(isExpanded ? nil : 2)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(item.content)
                                .accessibilityHint(isExpanded ? "点按收起排队消息" : "点按展开排队消息")

                            }

                            let imageCount = item.attachments?.filter(\.isImage).count ?? 0
                            if imageCount > 0 {
                                HStack(spacing: 4) {
                                    Image(systemName: "photo")
                                        .hcScaledFont(size: 10)
                                    Text("\(imageCount) 张图片")
                                        .font(.caption2)
                                }
                                .foregroundStyle(palette.textMuted)
                            }
                        }
                    }
                }
                if !isEditing {
                    Spacer(minLength: 4)

                    HStack(alignment: .center, spacing: HCPlatform.isMac ? 6 : 2) {
                        // Immediate Steer native bordered capsule: "↩ 引导运行"
                        Button {
                            Task {
                                _ = await scene.actOnFollowUp(messageId: item.id, action: .steer, sessionKey: rowSessionKey)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if isActing || isPromoting {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.uturn.left")
                                        .hcScaledFont(size: 10, weight: .semibold)
                                }
                                Text(isPromoting ? "发送中" : "引导运行")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .tint(palette.accent)
                        .frame(minHeight: HCPlatform.isMac ? 28 : HCComposerHitTarget.minimum)
                        .disabled(isActing || isPromoting)
                        .fixedSize(horizontal: true, vertical: false)

                        // Overflow actions menu ("···"): 上移 / 下移 / 编辑 / 删除
                        // Visual circle matches the `.small` bordered capsule (~28pt) while keeping
                        // a transparent 44pt touch hit target on touch screens (no 44pt filled gray circle).
                        Menu {
                            Button("引导当前运行（steer）：把追问交给当前任务") {
                                Task { _ = await scene.actOnFollowUp(messageId: item.id, action: .steer, sessionKey: rowSessionKey) }
                            }
                            .disabled(isActing || isPromoting)
                            if scene.canInterruptActiveWorkspaceRun {
                                Button("中断后执行：停止当前任务再执行追问") {
                                    Task { _ = await scene.actOnFollowUp(messageId: item.id, action: .interruptAndRun, sessionKey: rowSessionKey) }
                                }
                                .disabled(isActing || isPromoting)
                            }
                            Divider()
                            Button {
                                Task { _ = await scene.actOnFollowUp(messageId: item.id, action: .moveUp, sessionKey: rowSessionKey) }
                            } label: {
                                Label("上移", systemImage: "arrow.up")
                            }
                            .disabled(index == 0 || isActing || isPromoting)

                            Button {
                                Task { _ = await scene.actOnFollowUp(messageId: item.id, action: .moveDown, sessionKey: rowSessionKey) }
                            } label: {
                                Label("下移", systemImage: "arrow.down")
                            }
                            .disabled(index >= items.count - 1 || isActing || isPromoting)

                            Button {
                                editingDraft = item.content
                                editingId = item.id
                                editingSessionKey = rowSessionKey
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            .disabled(isActing || isPromoting)

                            Divider()

                            Button(role: .destructive) {
                                Task { _ = await scene.actOnFollowUp(messageId: item.id, action: .cancel, sessionKey: rowSessionKey) }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .disabled(isActing || isPromoting)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.caption.weight(.semibold))
                                .frame(width: 14, height: 14)
                        }
                        .menuIndicator(.hidden)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.circle)
                        .controlSize(.small)
                        .tint(palette.textSecondary)
                        .frame(
                            minWidth: HCPlatform.isMac ? 28 : HCComposerHitTarget.minimum,
                            minHeight: HCPlatform.isMac ? 28 : HCComposerHitTarget.minimum
                        )
                        .padding(.horizontal, HCPlatform.isMac ? 0 : -6)
                        .disabled(isActing || isPromoting)
                        .accessibilityLabel("排队消息操作")
                    }
                    .padding(.vertical, HCPlatform.isMac ? 0 : -4)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.isDark ? Color.white.opacity(0.06) : palette.elevated.opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.5)
                )
        )
    }
}
