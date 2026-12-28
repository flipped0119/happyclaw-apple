import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct WorkspaceSidebarIcon: View {
    @Environment(\.hcPalette) private var palette
    static let glyphColumnWidth: CGFloat = 26
    let workspace: WorkspaceGroup
    let showsAgentAvatar: Bool
    let customIcon: String?

    var body: some View {
        Group {
            switch HCWorkspaceIconResolver.resolve(workspace, customIcon: customIcon, showsAgentAvatar: showsAgentAvatar) {
            case .emoji(let emoji):
                Text(emoji).lineLimit(1)
            case .automatic(let kind):
                Image(systemName: kind.symbolName)
                    .foregroundStyle(palette.textSecondary)
            }
        }
        .hcFont(.meta)
        .frame(width: Self.glyphColumnWidth)
        .accessibilityHidden(true)
    }
}

struct WorkspaceAttentionSectionView: View {
    @Environment(\.hcPalette) private var palette
    let result: HCWorkspaceAttentionResult
    let avatarJids: Set<String>
    let prefs: WorkspaceSidebarPrefsStore?
    let onOpen: (HCWorkspaceAttentionCandidate) -> Void

    var body: some View {
        if !result.isEmpty {
            Section {
                ForEach(result.items) { candidate in
                    Button {
                        HCHaptics.light()
                        onOpen(candidate)
                    } label: {
                        HStack(spacing: 8) {
                            WorkspaceSidebarIcon(
                                workspace: candidate.workspace, showsAgentAvatar: avatarJids.contains(candidate.id),
                                customIcon: prefs?.customIcon(for: candidate.id)
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(candidate.workspace.name).hcFont(.meta, weight: .semibold).foregroundStyle(palette.textPrimary).lineLimit(1)
                                if let name = candidate.agentName, !name.isEmpty {
                                    Text(name).hcFont(.caption).foregroundStyle(palette.textSecondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 4)
                            if let signal = candidate.primarySignal {
                                HCStatusBadge(signal.label, tone: tone(for: signal), showDot: signal == .running).fixedSize()
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("dir-attention-\(candidate.id)")
                }
            } header: {
                HStack {
                    Text("进行中 / 待处理")
                    Spacer()
                    Text("\(result.totalCount)").monospacedDigit()
                }
            }
        }
    }

    private func tone(for signal: HCWorkspaceAttentionSignal) -> HCStatusTone {
        switch signal {
        case .waiting: .warning
        case .unread: .accent
        case .running: .success
        }
    }
}
