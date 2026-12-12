#if canImport(AppKit)
import SwiftUI
import HappyClawCore

/// macOS sidebar header (#189): the title-bar row carries the four section icons (the traffic lights
/// and the system sidebar toggle sit to their left), and the row below holds search plus one filter menu.
struct MacSidebarHeaderView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette

    let activeTab: AppTab
    let hasRunningSession: Bool
    @Binding var searchText: String
    @Binding var feedScope: SessionFeed.Scope
    @Binding var directoryMode: Bool
    let onNewSession: () -> Void

    private struct TabIcon: Identifiable {
        let tab: AppTab
        let title: String
        let systemImage: String
        let shortcut: String
        var id: String { tab.rawValue }
    }

    private let tabs: [TabIcon] = [
        TabIcon(tab: .chat, title: "对话", systemImage: "bubble.left.and.text.bubble.right", shortcut: "⌘1"),
        TabIcon(tab: .agents, title: "智能体", systemImage: "sparkles", shortcut: "⌘2"),
        TabIcon(tab: .automations, title: "自动化", systemImage: "bolt.badge.clock", shortcut: "⌘3"),
        TabIcon(tab: .platform, title: "设置", systemImage: "gearshape", shortcut: "⌘4"),
    ]

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 2) {
                Spacer(minLength: HCMacTitleBarInsetPolicy.collapsedDetailLeadingClearance)
                ForEach(tabs) { item in tabButton(item) }
            }
            .frame(height: 28)

            HStack(spacing: 6) {
                searchField
                filterMenu
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    private func tabButton(_ item: TabIcon) -> some View {
        let selected = activeTab == item.tab || (item.tab == .chat && activeTab == .workspaces)
        return Button {
            scene.selectedTab = item.tab
        } label: {
            Image(systemName: item.systemImage)
                .hcFont(.section, weight: selected ? .semibold : .regular)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                .foregroundStyle(selected ? palette.accent : palette.textSecondary)
                .frame(width: 30, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(selected ? palette.accentSoft : Color.clear)
                )
                .overlay(alignment: .topTrailing) {
                    if item.tab == .chat && hasRunningSession {
                        Circle().fill(palette.accent).frame(width: 5, height: 5).offset(x: -4, y: 4)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(item.title)（\(item.shortcut)）")
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(palette.textMuted)
            TextField(searchPlaceholder, text: $searchText)
                .textFieldStyle(.plain)
                .font(.subheadline)
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(palette.textMuted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.05))
        )
    }

    private var searchPlaceholder: String {
        switch activeTab {
        case .chat, .workspaces: return "搜索会话（⌘K 切换）"
        case .agents: return "搜索智能体"
        case .automations: return "搜索自动化与工作项"
        case .platform: return "搜索设置"
        }
    }

    @ViewBuilder
    private var filterMenu: some View {
        if activeTab == .chat || activeTab == .workspaces {
            Menu {
                Section("范围") {
                    scopeButton(title: "全部工作区", scope: .all)
                    ForEach(store.workspaces) { ws in
                        scopeButton(title: ws.name, scope: .workspace(ws.jid))
                    }
                }
                Section("显示") {
                    Toggle("按工作区目录查看", isOn: $directoryMode)
                }
                Section {
                    Button("新建会话", systemImage: "square.and.pencil", action: onNewSession)
                    Button("新建工作区…", systemImage: "folder.badge.plus") { scene.showCreateWorkspace = true }
                }
            } label: {
                Image(systemName: isFiltered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .hcFont(.meta, weight: .regular)
                    .foregroundStyle(isFiltered ? palette.accent : palette.textSecondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("筛选与新建")
            .accessibilityLabel("筛选与新建")
        }
    }

    private var isFiltered: Bool { feedScope != .all || directoryMode }

    private func scopeButton(title: String, scope: SessionFeed.Scope) -> some View {
        Button {
            feedScope = scope
        } label: {
            if feedScope == scope {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}
#endif
