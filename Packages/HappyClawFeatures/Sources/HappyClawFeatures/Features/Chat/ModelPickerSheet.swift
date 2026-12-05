import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Pure native iOS `List(.insetGrouped)` model selector with `.searchable`,
/// segmented reasoning effort `Picker`, connection filter `Menu`, and `HCSheetClose`.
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
            List {
                if let selection, !selection.availableEfforts.isEmpty {
                    Section("推理强度") {
                        Picker("推理强度", selection: effortBinding(for: selection)) {
                            ForEach(selection.availableEfforts, id: \.self) { effort in
                                Text(ModelEffortLabels.display(for: effort)).tag(effort)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                if let selection,
                   searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   selectedConnectionFilterId == nil {
                    Section("工作区默认") {
                        Button {
                            Task {
                                await store.resetModelToDefault()
                                dismiss()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.uturn.backward.circle")
                                    .foregroundStyle(palette.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("跟随默认模型")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    Text(selection.defaultDescription)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Spacer()
                                if !selection.isCustomSelection {
                                    Image(systemName: "checkmark")
                                        .fontWeight(.semibold)
                                        .foregroundStyle(palette.accent)
                                }
                            }
                        }
                    }
                }

                if filteredConnections.isEmpty {
                    if !searchText.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                            .listRowBackground(Color.clear)
                    } else {
                        ContentUnavailableView(
                            "暂无可用模型连接",
                            systemImage: "cpu",
                            description: Text("请先在 HappyClaw 网页端设置中配置模型连接。")
                        )
                        .listRowBackground(Color.clear)
                    }
                } else {
                    ForEach(filteredConnections) { connection in
                        Section {
                            ForEach(connection.models) { item in
                                modelRow(connection: connection, item: item)
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Text(connection.name)
                                Text(connection.kind.badgeTitle)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if connection.needsReauth {
                                    Text("需重新认证")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(palette.warning)
                                } else if !connection.usable {
                                    Text("不可用")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(palette.danger)
                                }
                            }
                            .textCase(nil)
                        }
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #endif
            .searchable(text: $searchText, prompt: "搜索连接或模型名称")
            .navigationTitle("选择模型")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose { dismiss() }
                if connections.count > 1 {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button {
                                selectedConnectionFilterId = nil
                            } label: {
                                Label("全部连接", systemImage: selectedConnectionFilterId == nil ? "checkmark" : "line.3.horizontal.decrease")
                            }
                            Divider()
                            ForEach(connections) { conn in
                                Button {
                                    selectedConnectionFilterId = conn.id
                                } label: {
                                    Label(conn.name, systemImage: selectedConnectionFilterId == conn.id ? "checkmark" : "cpu")
                                }
                            }
                        } label: {
                            Image(systemName: selectedConnectionFilterId == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                        }
                        .accessibilityLabel("按连接筛选")
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: store.activeModelSummary)
        }
    }

    private func modelRow(connection: ModelConnectionOption, item: ModelOptionItem) -> some View {
        let isSelected = isCurrentModel(connection: connection, item: item)
        let disabled = !connection.usable || !item.usable
        return Button {
            Task {
                await store.selectModel(item)
                dismiss()
            }
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.displayName)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(disabled ? .secondary : palette.textPrimary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if item.model != item.displayName && !item.model.isEmpty {
                            Text(item.model)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if let windowText = formattedContextWindow(item.contextWindow) {
                            Text(windowText)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 6)
                if isSelected {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(palette.accent)
                }
            }
        }
        .disabled(disabled)
    }

    private func effortBinding(for selection: SessionModelSelectionState) -> Binding<String> {
        let fallback = selection.availableEfforts.first ?? "medium"
        return Binding<String>(
            get: { selection.effectiveEffort ?? fallback },
            set: { next in Task { await store.selectEffort(next) } }
        )
    }

    private func isCurrentModel(connection: ModelConnectionOption, item: ModelOptionItem) -> Bool {
        guard let selection, selection.isCustomSelection else { return false }
        let sameConfig = (selection.selectedModelConfigId == (item.modelConfigId ?? connection.id))
        let sameModel = (selection.selectedModel == item.model)
            || (selection.selectedModel == nil && item.model.isEmpty)
        return sameConfig && sameModel
    }

    private func formattedContextWindow(_ tokens: Int?) -> String? {
        guard let tokens, tokens > 0 else { return nil }
        if tokens >= 1_000_000 {
            return String(format: "%.0fM", Double(tokens) / 1_000_000.0)
        }
        return "\(tokens / 1_000)K"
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
