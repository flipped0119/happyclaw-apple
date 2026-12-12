#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// macOS settings sidebar, laid out like System Settings: a compact account row, then grouped
/// 28pt rows with small colored icons and no disclosure chevrons (the detail opens beside it).
struct MacSettingsSidebarView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette

    let searchText: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                VStack(spacing: 1) {
                    accountRow
                    inboxRow
                }
                DomainLoadErrorRow(keys: store.domainErrors.keys.sorted())

                ForEach(PlatformMenu.sidebarCategories, id: \.self) { category in
                    let items = PlatformMenu.entries(in: category, matching: searchText)
                    if !items.isEmpty {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(category.rawValue)
                                .hcFont(.micro, weight: .semibold)
                                .foregroundStyle(palette.textMuted)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 3)
                            ForEach(items) { entry in destinationRow(entry) }
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .task(id: scene.selectedWorkspaceJid) {
            await store.loadPlatformOverviewIfNeeded()
            await store.refreshInbox()
        }
    }

    private var accountRow: some View {
        HCTelegramSelectableRow(
            isSelected: scene.selectedPlatformDestination == .settings,
            cornerRadius: 8,
            verticalPadding: 5
        ) {
            scene.selectedPlatformDestination = .settings
        } content: {
            HStack(spacing: 8) {
                HCBrandMark(size: 28)
                VStack(alignment: .leading, spacing: 0) {
                    Text(store.currentUser?.displayName ?? store.currentUser?.username ?? "HappyClaw")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(store.wsConnected ? palette.success : palette.warning)
                            .frame(width: 6, height: 6)
                        Text(store.wsConnected ? "已连接" : "重连中")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .help("账号与服务器设置")
    }

    private var inboxRow: some View {
        HCTelegramSelectableRow(
            isSelected: scene.selectedPlatformDestination == .inbox,
            cornerRadius: 7,
            verticalPadding: 4
        ) {
            scene.openPlatformDestination(.inbox)
        } content: {
            HStack(spacing: 8) {
                HCTelegramSettingsIcon(systemName: "tray", color: palette.accent, size: 20)
                Text("待处理收件箱")
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                Spacer(minLength: 4)
                if store.pendingInboxBadgeCount > 0 {
                    Text("\(store.pendingInboxBadgeCount)")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(palette.textSecondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("待处理收件箱，\(store.pendingInboxBadgeCount) 项")
        }
    }

    private func destinationRow(_ entry: PlatformMenu.Entry) -> some View {
        let dest = entry.destination
        let selected = (scene.selectedPlatformDestination ?? .appearance) == dest
        return HCTelegramSelectableRow(isSelected: selected, cornerRadius: 7, verticalPadding: 4) {
            scene.selectedPlatformDestination = dest
        } content: {
            HStack(spacing: 8) {
                HCTelegramSettingsIcon(
                    systemName: entry.systemImage,
                    color: HCPlatformIconStyle.color(for: dest),
                    size: 20
                )
                Text(entry.title)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }
}
#endif
