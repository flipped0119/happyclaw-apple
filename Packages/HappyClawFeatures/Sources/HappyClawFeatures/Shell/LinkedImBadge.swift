import SwiftUI
import HappyClawDesignSystem
import HappyClawKit

/// Compact badge rendered on session rows when a session is linked to one or more IM / Feishu chats.
struct HCLinkedImBadge: View {
    @Environment(\.hcPalette) private var palette
    let groups: [LinkedImGroup]

    init(groups: [LinkedImGroup]?) {
        self.groups = groups ?? []
    }

    var body: some View {
        if !groups.isEmpty {
            HStack(spacing: 3) {
                Image(systemName: iconName)
                    .hcFont(.micro, weight: .medium)
                Text(labelText)
                    .hcFont(.micro, weight: .medium)
                    .lineLimit(1)
            }
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(
                    palette.isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
                )
            )
            .accessibilityLabel("已绑定 \(groups.map(\.name).joined(separator: "、"))")
        }
    }

    private var isFeishuPrimary: Bool {
        groups.contains { $0.jid.lowercased().hasPrefix("feishu:") }
    }

    private var iconName: String {
        isFeishuPrimary ? "paperplane.fill" : "link"
    }

    private var labelText: String {
        if groups.count == 1, let first = groups.first {
            let prefix = ImBindingPolicy.channelDisplayName(ImBindingPolicy.inferChannelType(fromJid: first.jid))
            return prefix
        }
        return isFeishuPrimary ? "飞书 ×\(groups.count)" : "IM ×\(groups.count)"
    }
}
