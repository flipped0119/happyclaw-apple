import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native bottom-sheet model selector with 1:1 parity to HappyClaw Web `ModelSelector.tsx`.
/// Preserves connection groups (`official` / `third_party` / `codex`), default inheritance source,
/// relay pass-through rows ("由中转站决定"), context window badges, usable/reauth status,
/// search + connection filter chips, and reasoning effort switching.
struct ModelPickerSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var selectedConnectionFilterId: String?

    private var selection: SessionModelSelectionState? {
        store.activeModelSelection
    }

    private var connections: [ModelConnectionOption] {
        if let selection, !selection.connections.isEmpty {
            return selection.connections
        }
        // Graceful fallback if only flat options are cached.
        let grouped = Dictionary(grouping: store.activeModelOptions) { option in
            option.modelConfigId ?? option.provider ?? "default"
        }
        return grouped.keys.sorted().compactMap { key in
            guard let items = grouped[key], let first = items.first else { return nil }
            return ModelConnectionOption(
                id: key,
                name: first.provider ?? "默认连接",
                kind: first.connectionKind,
                defaultModel: first.model,
                usable: first.usable,
                needsReauth: first.needsReauth,
                models: items
            )
        }
    }

    private var filteredConnections: [ModelConnectionOption] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return connections.compactMap { connection in
            if let filterId = selectedConnectionFilterId, connection.id != filterId {
                return nil
            }
            guard !query.isEmpty else { return connection }
            let connectionMatches = connection.name.lowercased().contains(query)
                || connection.kind.badgeTitle.lowercased().contains(query)
                || connection.kind.rawValue.lowercased().contains(query)
            if connectionMatches {
                return connection
            }
            let matchedModels = connection.models.filter { item in
                item.displayName.lowercased().contains(query)
                    || item.model.lowercased().contains(query)
                    || (item.provider?.lowercased().contains(query) ?? false)
            }
            guard !matchedModels.isEmpty else { return nil }
            return ModelConnectionOption(
                id: connection.id,
                name: connection.name,
                kind: connection.kind,
                defaultModel: connection.defaultModel,
                usable: connection.usable,
                needsReauth: connection.needsReauth,
                models: matchedModels
            )
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Search Field
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline)
                            .foregroundStyle(palette.textMuted)
                        TextField("搜索连接或模型名称…", text: $searchText)
                            .font(.subheadline)
                            .foregroundStyle(palette.textPrimary)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(palette.textMuted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .hcPaperCard(cornerRadius: 12)

                    // Reasoning Effort Selector (shown when active model exposes effort tiers)
                    if let selection, !selection.availableEfforts.isEmpty {
                        effortSection(selection: selection)
                    }

                    // Connection Filter Chips (when multiple connections exist)
                    if connections.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                filterChip(title: "全部连接", isActive: selectedConnectionFilterId == nil) {
                                    selectedConnectionFilterId = nil
                                }
                                ForEach(connections) { conn in
                                    filterChip(
                                        title: conn.name,
                                        isActive: selectedConnectionFilterId == conn.id
                                    ) {
                                        selectedConnectionFilterId = (selectedConnectionFilterId == conn.id) ? nil : conn.id
                                    }
                                }
                            }
                        }
                    }

                    // Default Inheritance Row (1:1 with Web default section)
                    if let selection, searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       selectedConnectionFilterId == nil {
                        defaultModelRow(selection: selection)
                    }

                    // Grouped Connection Sections
                    if filteredConnections.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "cpu")
                                .font(.title2)
                                .foregroundStyle(palette.textMuted)
                            Text(connections.isEmpty ? "当前工作区尚未配置可用模型连接" : "没有匹配的模型")
                                .font(.subheadline)
                                .foregroundStyle(palette.textMuted)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                    } else {
                        ForEach(filteredConnections) { connection in
                            connectionSection(connection)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("选择模型")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    // MARK: - Subviews

    private func filterChip(title: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(isActive ? .semibold : .medium))
                .foregroundStyle(isActive ? palette.accent : palette.textSecondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(isActive ? palette.accentSoft : palette.elevated)
                        .overlay(
                            Capsule().strokeBorder(
                                isActive ? palette.accent.opacity(0.45) : palette.border.opacity(0.8),
                                lineWidth: 0.75
                            )
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func effortSection(selection: SessionModelSelectionState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("推理强度")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                Spacer()
                if let eff = selection.effectiveEffort {
                    Text(ModelEffortLabels.display(for: eff))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
            }
            HStack(spacing: 6) {
                ForEach(selection.availableEfforts, id: \.self) { effort in
                    let isSelected = selection.effectiveEffort == effort
                    Button {
                        Task { await store.selectEffort(effort) }
                    } label: {
                        Text(ModelEffortLabels.display(for: effort))
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? palette.onAccent : palette.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isSelected ? palette.accent : palette.surface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(
                                                isSelected ? Color.clear : palette.border.opacity(0.75),
                                                lineWidth: 0.7
                                            )
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .hcPaperCard(cornerRadius: 14)
    }

    private func defaultModelRow(selection: SessionModelSelectionState) -> some View {
        let isDefaultActive = !selection.isCustomSelection
        return Button {
            Task {
                await store.resetModelToDefault()
                dismiss()
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selection.defaultConnectionMissing ? "exclamationmark.triangle.fill" : "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(selection.defaultConnectionMissing ? palette.warning : palette.accent)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(selection.defaultConnectionMissing ? palette.warning.opacity(0.14) : palette.accentSoft)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(selection.defaultSource.displayLabel)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        HCStatusBadge("默认", tone: isDefaultActive ? .accent : .neutral)
                    }
                    Text(selection.defaultDescription)
                        .font(.caption)
                        .foregroundStyle(selection.defaultConnectionMissing ? palette.warning : palette.textMuted)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                if isDefaultActive {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(palette.accent)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isDefaultActive ? palette.accentSoft.opacity(0.55) : palette.elevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(
                                isDefaultActive ? palette.accent.opacity(0.45) : palette.border.opacity(0.8),
                                lineWidth: isDefaultActive ? 1.0 : 0.75
                            )
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func connectionSection(_ connection: ModelConnectionOption) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(connection.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                HCStatusBadge(connection.kind.badgeTitle, tone: badgeTone(for: connection.kind))
                if connection.needsReauth {
                    HCStatusBadge("需重新授权", tone: .warning)
                } else if !connection.usable {
                    HCStatusBadge("不可用", tone: .danger)
                }
                Spacer()
                Text("\(connection.models.count) 项")
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
            }
            .padding(.horizontal, 4)

            VStack(spacing: 6) {
                ForEach(connection.models) { option in
                    modelRow(option)
                }
            }
        }
    }

    private func modelRow(_ option: ModelOptionItem) -> some View {
        let isSelected = selection?.isSelected(option: option) ?? false
        let showTechnicalId = !option.isRelayPassthrough
            && option.displayName.caseInsensitiveCompare(option.model) != .orderedSame

        return Button {
            guard option.usable else { return }
            Task {
                await store.selectModel(option)
                dismiss()
            }
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(option.displayName)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(option.usable ? palette.textPrimary : palette.textMuted)
                            .lineLimit(1)
                        if let window = option.formattedContextWindow {
                            Text(window)
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(palette.textMuted)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.surface))
                        }
                    }

                    if option.isRelayPassthrough {
                        Text("使用中转站服务端默认模型")
                            .font(.caption2)
                            .foregroundStyle(palette.textMuted)
                    } else if showTechnicalId {
                        Text(option.model)
                            .font(.caption2.monospaced())
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if !option.efforts.isEmpty {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                }

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(palette.accent)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(isSelected ? palette.accentSoft.opacity(0.6) : palette.elevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(
                                isSelected ? palette.accent.opacity(0.45) : palette.border.opacity(0.75),
                                lineWidth: isSelected ? 1.0 : 0.7
                            )
                    )
            )
            .opacity(option.usable ? 1.0 : 0.55)
        }
        .buttonStyle(.plain)
        .disabled(!option.usable)
    }

    private func badgeTone(for kind: ModelConnectionKind) -> HCStatusTone {
        switch kind {
        case .official: return .accent
        case .thirdParty: return .neutral
        case .codex: return .success
        }
    }
}

enum ModelEffortLabels {
    static func display(for raw: String) -> String {
        switch raw.lowercased() {
        case "low": return "低"
        case "medium": return "中"
        case "high": return "高"
        case "xhigh": return "超高"
        case "max": return "极致"
        default: return raw
        }
    }
}
