import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native iOS 26 Liquid Glass `List(.insetGrouped)` model selector with 1:1 parity to HappyClaw Web `ModelSelector.tsx`.
/// Uses `.searchable`, segmented reasoning effort `Picker`, connection filter `Menu`, and `HCSheetClose`
/// layered over a translucent Liquid Glass backdrop with frosted glass rows and full, non-truncated model names.
struct ModelPickerSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    private struct FilterInputs: Equatable {
        let selectionConnections: [ModelConnectionOption]
        let fallbackOptions: [ModelOptionItem]
        let searchText: String
        let selectedConnectionFilterId: String?
        let favoriteModelKeys: [String]
    }

    @State private var searchText = ""
    @State private var selectedConnectionFilterId: String?
    @State private var cachedConnections: [ModelConnectionOption] = []
    @State private var cachedFilteredConnections: [ModelConnectionOption] = []
    @State private var cachedFavoriteItems: [(connection: ModelConnectionOption, item: ModelOptionItem)] = []
    @State private var hasComputedLists = false

    private var selection: SessionModelSelectionState? {
        scene.activeModelSelection
    }

    private var filterInputs: FilterInputs {
        FilterInputs(
            selectionConnections: selection?.connections ?? [],
            fallbackOptions: scene.activeModelOptions,
            searchText: searchText,
            selectedConnectionFilterId: selectedConnectionFilterId,
            favoriteModelKeys: store.favoriteModelKeys
        )
    }

    private var connections: [ModelConnectionOption] {
        hasComputedLists
            ? cachedConnections
            : Self.resolveConnections(
                selectionConnections: selection?.connections ?? [],
                fallbackOptions: scene.activeModelOptions
            )
    }

    private var filteredConnections: [ModelConnectionOption] {
        hasComputedLists
            ? cachedFilteredConnections
            : Self.filterConnections(
                connections,
                searchText: searchText,
                selectedConnectionFilterId: selectedConnectionFilterId
            )
    }

    private var favoriteItems: [(connection: ModelConnectionOption, item: ModelOptionItem)] {
        hasComputedLists
            ? cachedFavoriteItems
            : Self.resolveFavoriteItems(
                from: filteredConnections,
                favoriteKeys: store.favoriteModelKeys
            )
    }

    private static func resolveConnections(
        selectionConnections: [ModelConnectionOption],
        fallbackOptions: [ModelOptionItem]
    ) -> [ModelConnectionOption] {
        if !selectionConnections.isEmpty {
            return selectionConnections
        }
        let grouped = Dictionary(grouping: fallbackOptions) { option in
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

    private static func filterConnections(
        _ connections: [ModelConnectionOption],
        searchText: String,
        selectedConnectionFilterId: String?
    ) -> [ModelConnectionOption] {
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

    private static func resolveFavoriteItems(
        from filteredConnections: [ModelConnectionOption],
        favoriteKeys: [String]
    ) -> [(connection: ModelConnectionOption, item: ModelOptionItem)] {
        guard !favoriteKeys.isEmpty else { return [] }
        var lookup: [String: (ModelConnectionOption, ModelOptionItem)] = [:]
        for conn in filteredConnections {
            for item in conn.models {
                let key = AppStore.favoriteModelKey(configId: item.modelConfigId, model: item.model)
                lookup[key] = (conn, item)
            }
        }
        return favoriteKeys.compactMap { lookup[$0] }
    }

    private func recomputeDerivedLists(from inputs: FilterInputs) {
        let resolved = Self.resolveConnections(
            selectionConnections: inputs.selectionConnections,
            fallbackOptions: inputs.fallbackOptions
        )
        let filtered = Self.filterConnections(
            resolved,
            searchText: inputs.searchText,
            selectedConnectionFilterId: inputs.selectedConnectionFilterId
        )
        cachedConnections = resolved
        cachedFilteredConnections = filtered
        cachedFavoriteItems = Self.resolveFavoriteItems(
            from: filtered,
            favoriteKeys: inputs.favoriteModelKeys
        )
        hasComputedLists = true
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ambientGlassBackdrop

                List {
                    Section {
                        Text("模型与推理强度将在下一轮生效。切换模型时保留当前强度；若新模型不支持，则采用其默认强度。")
                            .font(.footnote)
                        if let error = store.modelUpdateError {
                            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(palette.danger)
                        }
                        if store.isUpdatingModelSelection { ProgressView("正在提交…") }
                    }
                    if let selection, !selection.effortSwitchTargets.isEmpty {
                        let targets = selection.effortSwitchTargets
                        let usesSiblingVariants = targets.contains { $0.targetModel != nil }
                        Section {
                            ScrollView(.horizontal) {
                                HStack(spacing: 8) {
                                    ForEach(targets) { target in
                                        let active = target.isCurrent
                                        Button {
                                            HCHaptics.selection()
                                            Task {
                                                await scene.applyEffortTarget(target, in: selection)
                                            }
                                        } label: {
                                            HStack(spacing: 5) {
                                                if active {
                                                    Image(systemName: "checkmark")
                                                        .hcScaledFont(size: 11, weight: .bold)
                                                }
                                                Text(ModelEffortLabels.display(for: target.effort))
                                                    .font(.subheadline.weight(active ? .semibold : .medium))
                                            }
                                            .foregroundStyle(active ? palette.onAccent : palette.textPrimary)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 9)
                                            .background(
                                                Capsule()
                                                    .fill(active ? palette.accent : (palette.isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.055)))
                                            )
                                            .contentShape(Capsule())
                                        }
                                        .buttonStyle(HCTactileButtonStyle(.capsule))
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .scrollIndicators(.hidden)
                            .listRowBackground(glassRowBackground(highlighted: false))
                        } header: {
                            HStack(spacing: 6) {
                                Image(systemName: "brain.head.profile")
                                    .foregroundStyle(palette.accent)
                                Text(usesSiblingVariants ? "推理强度（自动切换同系列档位）" : "推理强度")
                                Spacer()
                                if let eff = targets.first(where: \.isCurrent)?.effort ?? selection.effectiveEffort {
                                    Text(ModelEffortLabels.display(for: eff))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(palette.accent)
                                }
                            }
                            .textCase(nil)
                        }
                    }

                    if let selection,
                       searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       selectedConnectionFilterId == nil {
                        Section("工作区默认") {
                            let isDefaultActive = !selection.isCustomSelection
                            Button {
                                HCHaptics.selection()
                                Task {
                                    if await scene.resetModelToDefault() { dismiss() }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(
                                                (selection.defaultConnectionMissing ? palette.warning : palette.accent)
                                                    .opacity(palette.isDark ? 0.24 : 0.14)
                                            )
                                        Image(systemName: selection.defaultConnectionMissing ? "exclamationmark.triangle.fill" : "wand.and.stars")
                                            .hcScaledFont(size: 13, weight: .semibold)
                                            .foregroundStyle(selection.defaultConnectionMissing ? palette.warning : palette.accent)
                                    }
                                    .frame(width: 32, height: 32)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(selection.defaultSource.displayLabel)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(palette.textPrimary)
                                            HCStatusBadge("默认", tone: isDefaultActive ? .accent : .neutral)
                                        }
                                        Text(selection.defaultDescription)
                                            .font(.caption)
                                            .foregroundStyle(selection.defaultConnectionMissing ? palette.warning : palette.textSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: 6)
                                    if isDefaultActive {
                                        selectedCheckmarkBadge
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                            .listRowBackground(glassRowBackground(highlighted: isDefaultActive))
                        }
                    }

                    if !favoriteItems.isEmpty {
                        Section {
                            ForEach(favoriteItems, id: \.item.id) { pair in
                                modelRow(connection: pair.connection, item: pair.item, showProviderBadge: true)
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Image(systemName: "star.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.orange)
                                Text("常用收藏")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                            }
                            .textCase(nil)
                        }
                    }

                    if filteredConnections.isEmpty {
                        if !searchText.isEmpty {
                            ContentUnavailableView.search(text: searchText)
                                .listRowBackground(Color.clear)
                        } else if store.isLoadingModelSelection {
                            VStack(spacing: 10) {
                                ProgressView()
                                Text("正在加载可用模型连接…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                            .listRowBackground(Color.clear)
                        } else if let error = store.modelSelectionError {
                            ContentUnavailableView {
                                Label("加载模型连接失败", systemImage: "exclamationmark.triangle")
                            } description: {
                                Text(error)
                            } actions: {
                                Button("重新加载") {
                                    Task { await scene.loadActiveModelSelection(force: true) }
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            .listRowBackground(Color.clear)
                        } else {
                            ContentUnavailableView {
                                Label("暂无可用模型连接", systemImage: "cpu")
                            } description: {
                                Text("请先在 HappyClaw 网页端设置中配置模型连接，或点击下方刷新。")
                            } actions: {
                                Button("重新刷新") {
                                    Task { await scene.loadActiveModelSelection(force: true) }
                                }
                                .buttonStyle(.bordered)
                            }
                            .listRowBackground(Color.clear)
                        }
                    } else {
                        ForEach(filteredConnections) { connection in
                            Section {
                                ForEach(connection.models) { item in
                                    modelRow(connection: connection, item: item)
                                }
                            } header: {
                                connectionSectionHeader(connection)
                            }
                        }
                    }
                }
                .hcGroupedListStyle()
            }
            .searchable(text: $searchText, prompt: "搜索连接或模型名称")
            .interactiveDismissDisabled(store.isUpdatingModelSelection)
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
                                    Label(conn.name, systemImage: selectedConnectionFilterId == conn.id ? "checkmark" : vendorIcon(for: conn.kind))
                                }
                            }
                        } label: {
                            Image(systemName: selectedConnectionFilterId == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                        }
                        .accessibilityLabel("按连接筛选")
                    }
                }
            }
            .onChange(of: filterInputs, initial: true) { _, inputs in
                recomputeDerivedLists(from: inputs)
            }
            .task(id: scene.activeSessionKey ?? scene.selectedWorkspaceJid) {
                await scene.loadActiveModelSelection(force: connections.isEmpty)
            }
            .refreshable {
                await scene.loadActiveModelSelection(force: true)
            }
        }
    }

    // MARK: - Zero-Jank Themed Backdrop & Rows (Eliminates Nested Material Frame Drops)

    private var ambientGlassBackdrop: some View {
        palette.canvas
            .ignoresSafeArea()
    }

    private func glassRowBackground(highlighted: Bool) -> some View {
        Rectangle()
            .fill(highlighted ? palette.accentSoft : palette.surface)
    }

    private func connectionSectionHeader(_ connection: ModelConnectionOption) -> some View {
        let accentTint = vendorColor(for: connection.kind)
        return HStack(spacing: 7) {
            Image(systemName: vendorIcon(for: connection.kind))
                .font(.caption.weight(.semibold))
                .foregroundStyle(accentTint)
            Text(connection.name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
            HCStatusBadge(connection.kind.badgeTitle, tone: badgeTone(for: connection.kind))
            Spacer(minLength: 6)
            if connection.needsReauth {
                HCStatusBadge("需重新登录", tone: .warning)
            } else if !connection.usable {
                HCStatusBadge("缺少凭据", tone: .danger)
            } else {
                Text("\(connection.models.count) 项")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(palette.textMuted)
            }
        }
        .textCase(nil)
    }

    private func modelRow(
        connection: ModelConnectionOption,
        item: ModelOptionItem,
        showProviderBadge: Bool = false
    ) -> some View {
        let isSelected = selection?.isSelected(option: item) ?? isCurrentModel(connection: connection, item: item)
        let isFavorite = store.isFavoriteModel(item)
        let disabled = !connection.usable || !item.usable
        let showTechnicalId = !item.isRelayPassthrough
            && !item.model.isEmpty
            && item.displayName.caseInsensitiveCompare(item.model) != .orderedSame

        return HStack(alignment: .center, spacing: 8) {
            Button {
                guard !disabled else { return }
                HCHaptics.selection()
                Task {
                    if await scene.selectModel(item) { dismiss() }
                }
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        // Full non-truncated model name (wraps cleanly across lines)
                        Text(item.displayName)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(disabled ? palette.textMuted : palette.textPrimary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)

                        if showProviderBadge {
                            Text(connection.name)
                                .font(.caption2)
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(1)
                        }

                        if item.isRelayPassthrough {
                            Text("由中转站服务端决定实际模型")
                                .font(.caption2)
                                .foregroundStyle(palette.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if showTechnicalId {
                            Text(item.model)
                                .font(.caption2.monospaced())
                                .foregroundStyle(palette.textSecondary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if item.formattedContextWindow != nil || !item.efforts.isEmpty {
                            HStack(spacing: 6) {
                                if let windowText = item.formattedContextWindow ?? formattedContextWindow(item.contextWindow) {
                                    Text(windowText)
                                        .hcScaledFont(size: 10, weight: .semibold, design: .monospaced)
                                        .foregroundStyle(palette.textSecondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            Capsule()
                                                .fill(palette.isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.055))
                                        )
                                }
                                if !item.efforts.isEmpty {
                                    HStack(spacing: 2) {
                                        Image(systemName: "slider.horizontal.3")
                                            .hcScaledFont(size: 9, weight: .semibold)
                                        Text("可调推理")
                                            .hcScaledFont(size: 10, weight: .medium)
                                    }
                                    .foregroundStyle(palette.textMuted)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        Capsule()
                                            .fill(palette.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
                                    )
                                }
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    if isSelected {
                        selectedCheckmarkBadge
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)

            Button {
                store.toggleFavoriteModel(item)
            } label: {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .hcScaledFont(size: 14, weight: .semibold)
                    .foregroundStyle(isFavorite ? .orange : palette.textMuted.opacity(0.65))
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
                    .hcSymbolBounce(value: isFavorite)
            }
            .buttonStyle(HCTactileButtonStyle(.icon))
            .accessibilityLabel(isFavorite ? "取消收藏模型" : "收藏常用模型")
        }
        .padding(.vertical, 3)
        .opacity(disabled ? 0.5 : 1.0)
        .listRowBackground(glassRowBackground(highlighted: isSelected))
    }

    private var selectedCheckmarkBadge: some View {
        Image(systemName: "checkmark.circle.fill")
            .hcScaledFont(size: 20, weight: .semibold)
            .symbolRenderingMode(.palette)
            .foregroundStyle(palette.onAccent, palette.accent)
            .shadow(color: palette.accent.opacity(0.32), radius: 4, y: 1)
    }

    private func effortBinding(for selection: SessionModelSelectionState) -> Binding<String> {
        let fallback = selection.availableEfforts.first ?? "medium"
        return Binding<String>(
            get: { selection.effectiveEffort ?? fallback },
            set: { next in Task { await scene.selectEffort(next) } }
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

    // MARK: - Vendor Semantics

    private func badgeTone(for kind: ModelConnectionKind) -> HCStatusTone {
        switch kind {
        case .official: return .accent
        case .thirdParty: return .neutral
        case .codex: return .success
        }
    }

    private func vendorColor(for kind: ModelConnectionKind) -> Color {
        switch kind {
        case .official: return palette.accent
        case .thirdParty: return Color(red: 0.34, green: 0.52, blue: 0.94)
        case .codex: return palette.success
        }
    }

    private func vendorIcon(for kind: ModelConnectionKind) -> String {
        switch kind {
        case .official: return "sparkles"
        case .thirdParty: return "network"
        case .codex: return "cpu"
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
