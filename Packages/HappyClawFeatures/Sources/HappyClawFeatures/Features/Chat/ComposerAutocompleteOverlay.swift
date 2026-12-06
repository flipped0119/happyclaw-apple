import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Lightweight slash (`/`) command and `@` workspace-file autocomplete panel shown above
/// `GlassChatComposer` (modeled after Scarf `IOSSlashCommandMenu` & Hermex `ComposerSlashTrigger`, MIT).
enum ComposerAutocompleteTrigger: Equatable {
    case slash(query: String, range: Range<String.Index>)
    case file(query: String, range: Range<String.Index>)

    static func detect(in text: String) -> ComposerAutocompleteTrigger? {
        guard !text.isEmpty else { return nil }
        // Inspect the trailing token after the last whitespace/newline.
        let tokenStart: String.Index
        if let lastBreak = text.lastIndex(where: { $0.isWhitespace || $0.isNewline }) {
            tokenStart = text.index(after: lastBreak)
        } else {
            tokenStart = text.startIndex
        }
        guard tokenStart < text.endIndex else { return nil }
        let token = String(text[tokenStart...])
        let range = tokenStart ..< text.endIndex
        if token.hasPrefix("/") && tokenStart == text.startIndex {
            return .slash(query: String(token.dropFirst()), range: range)
        }
        if token.hasPrefix("@") && !token.hasPrefix("@\"") {
            return .file(query: String(token.dropFirst()), range: range)
        }
        return nil
    }
}

struct ComposerSlashOption: Identifiable, Equatable {
    let id: String
    let command: String
    let title: String
    let subtitle: String
    let systemImage: String
}

struct ComposerAutocompleteOverlay: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette

    let trigger: ComposerAutocompleteTrigger
    let onApplyReplacement: (String, Range<String.Index>) -> Void

    private var slashOptions: [ComposerSlashOption] {
        let builtins: [ComposerSlashOption] = [
            ComposerSlashOption(id: "cmd:clear", command: "/clear", title: "/clear", subtitle: "清空当前会话上下文", systemImage: "arrow.counterclockwise"),
            ComposerSlashOption(id: "cmd:fresh", command: "/fresh ", title: "/fresh", subtitle: "开启新窗口并携带交接备注", systemImage: "sparkles.rectangle.stack"),
        ]
        let skillItems = store.skills.filter(\.enabled).map { skill in
            ComposerSlashOption(
                id: "skill:\(skill.id)",
                command: "/\(skill.name) ",
                title: "/\(skill.name)",
                subtitle: skill.description ?? "调用已启用 Skill",
                systemImage: "wand.and.stars"
            )
        }
        let all = builtins + skillItems
        guard case let .slash(query, _) = trigger else { return [] }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(all.prefix(8)) }
        return Array(all.filter {
            $0.title.lowercased().contains(q) || $0.subtitle.lowercased().contains(q)
        }.prefix(8))
    }

    private var fileOptions: [WorkspaceFileEntry] {
        guard case let .file(query, _) = trigger else { return [] }
        let files = store.activeFiles.filter { !$0.isDirectory }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(files.prefix(8)) }
        return Array(files.filter {
            $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q)
        }.prefix(8))
    }

    var body: some View {
        switch trigger {
        case let .slash(_, range):
            if !slashOptions.isEmpty {
                panelContainer(title: "命令与技能") {
                    ForEach(slashOptions) { item in
                        Button {
                            HCHaptics.selection()
                            onApplyReplacement(item.command, range)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.systemImage)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.accent)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.title)
                                        .font(.caption.weight(.semibold).monospaced())
                                        .foregroundStyle(palette.textPrimary)
                                    Text(item.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(palette.textSecondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        case let .file(_, range):
            if !fileOptions.isEmpty {
                panelContainer(title: "引用工作区文件") {
                    ForEach(fileOptions) { file in
                        Button {
                            HCHaptics.selection()
                            onApplyReplacement("@\"\(file.path)\" ", range)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "doc.text")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.accent)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(file.name)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                    Text(file.path)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(palette.textMuted)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func panelContainer<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(palette.textMuted)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    content()
                }
            }
            .frame(maxHeight: 200)
        }
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(palette.border.opacity(0.8), lineWidth: 0.75)
                )
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.28 : 0.08), radius: 12, y: 4)
    }
}
