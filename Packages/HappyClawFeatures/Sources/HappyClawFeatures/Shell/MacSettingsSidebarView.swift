#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// macOS settings sidebar, laid out like System Settings: a system sidebar `List` with the account
/// row on top, then grouped rows with small colored icons. Selection, hover, focus ring and
/// keyboard navigation (↑/↓) come from AppKit's source list instead of custom row chrome.
struct MacSettingsSidebarView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette

    let searchText: String

    private var selection: Binding<PlatformDestination?> {
        Binding(
            get: { scene.selectedPlatformDestination ?? .appearance },
            set: { destination in
                if let destination { scene.openPlatformDestination(destination) }
            }
        )
    }

    var body: some View {
        List(selection: selection) {
            Section {
                // 搜索时账号行让位给结果里的「账号与服务器设置」，避免两行同一个选中值。
                if searchText.isEmpty { accountRow.tag(PlatformDestination.settings) }
                inboxRow.tag(PlatformDestination.inbox)
                DomainLoadErrorRow(keys: store.domainErrors.keys.sorted())
            }

            ForEach(PlatformMenu.sidebarCategories, id: \.self) { category in
                // 账号行已代表「账号与服务器设置」，不搜索时不再重复一行同一个选中值。
                let items = PlatformMenu.entries(in: category, matching: searchText)
                    .filter { !searchText.isEmpty || $0.destination != .settings }
                if !items.isEmpty {
                    Section(category.rawValue) {
                        ForEach(items) { entry in
                            destinationRow(entry).tag(entry.destination)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .task(id: scene.selectedWorkspaceJid) {
            await store.loadPlatformOverviewIfNeeded()
            await store.refreshInbox()
        }
    }

    private var accountRow: some View {
        HStack(spacing: 8) {
            HCBrandMark(size: 28)
            VStack(alignment: .leading, spacing: 0) {
                Text(store.currentUser?.displayName ?? store.currentUser?.username ?? "HappyClaw")
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Circle()
                        .fill(store.wsConnected ? palette.success : palette.warning)
                        .frame(width: 6, height: 6)
                    Text(store.wsConnected ? "已连接" : "重连中")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .help("账号与服务器设置")
    }

    private var inboxRow: some View {
        HStack(spacing: 8) {
            HCTelegramSettingsIcon(systemName: "tray", color: palette.accent, size: 20)
            Text("待处理收件箱")
            Spacer(minLength: 4)
            if store.pendingInboxBadgeCount > 0 {
                Text("\(PendingInbox.badgeText(for: store.pendingInboxBadgeCount) ?? "0")")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("待处理收件箱，\(store.pendingInboxBadgeCount) 项")
    }

    private func destinationRow(_ entry: PlatformMenu.Entry) -> some View {
        HStack(spacing: 8) {
            HCTelegramSettingsIcon(
                systemName: entry.systemImage,
                color: HCPlatformIconStyle.color(for: entry.destination),
                size: 20
            )
            Text(entry.title)
                .lineLimit(1)
        }
    }
}
#endif
