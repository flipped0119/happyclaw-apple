import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// The plan progress card above the message list (aligned with Web `TodoProgressPanel`).
///
/// `SceneSession.activeTodos` reads the active session's live turn cell, which is updated as
/// plans change. Keeping this view as a self-contained leaf isolates `ChatFeatureView` from
/// per-token / per-todo invalidations.
struct ChatActiveTodosStrip: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hcScenePhase) private var scenePhase
    var isKeyboardActive: Bool = false
    @State private var expansion = HCChatTodoPlanExpansionState()

    var body: some View {
        let todos = scene.activeTodos
        Group {
            if !todos.isEmpty && !isKeyboardActive {
                let summary = HCChatTodoPlanSummary(todos: todos)
                let isExpanded = expansion.isExpanded(for: summary)

                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        HCHaptics.selection()
                        withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                            expansion.toggle(for: summary)
                        }
                    } label: {
                        headerRow(summary: summary, isExpanded: isExpanded)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("chat-todo-progress-toggle")
                    .accessibilityLabel("\(summary.headerTitle) \(summary.countText)")
                    .accessibilityValue(isExpanded ? "已展开" : "已折叠")
                    .accessibilityHint(isExpanded ? "轻点折叠计划列表" : "轻点展开查看计划步骤")

                    if isExpanded {
                        Divider()
                            .overlay(palette.border.opacity(0.45))
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(todos) { todo in
                                todoRow(todo)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: HappyClawRadius.md.value, style: .continuous)
                        .fill(palette.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: HappyClawRadius.md.value, style: .continuous)
                        .strokeBorder(palette.border.opacity(palette.isDark ? 0.45 : 0.65), lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: HappyClawRadius.md.value, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)
                .accessibilityIdentifier("chat-todo-progress-panel")
                .onChange(of: summary.resetKey, initial: true) { _, _ in
                    withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                        _ = expansion.reconcile(with: summary)
                    }
                }
            }
        }
        .onChange(of: todos.isEmpty) { _, isEmpty in
            if isEmpty {
                expansion.reset()
            }
        }
    }

    private func headerRow(summary: HCChatTodoPlanSummary, isExpanded: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: summary.isAllDone ? "checkmark.circle.fill" : "checklist")
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(summary.isAllDone ? palette.success : palette.accent)
                .accessibilityHidden(true)

            Text(summary.headerTitle)
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.textPrimary)

            Text(summary.countText)
                .hcFont(.caption, weight: .medium)
                .monospacedDigit()
                .hcNumericTransition()
                .foregroundStyle(palette.textSecondary)

            Spacer(minLength: 8)

            GeometryReader { proxy in
                let fillWidth = max(0, min(proxy.size.width, proxy.size.width * summary.progress))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.border.opacity(0.65))
                    Capsule()
                        .fill(summary.isAllDone ? palette.success : palette.accent)
                        .frame(width: fillWidth)
                        .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: summary.progress)
                }
            }
            .frame(width: 72, height: 4)
            .accessibilityHidden(true)

            Image(systemName: "chevron.down")
                .hcFont(.micro, weight: .semibold)
                .foregroundStyle(palette.textMuted)
                .rotationEffect(.degrees(isExpanded ? 180 : 0))
                .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: isExpanded)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func todoRow(_ todo: TodoItem) -> some View {
        let isDone = todo.status == "completed"
        let isActive = todo.status == "in_progress"
        let animateActive = HCAmbientAnimationGate.shouldAnimate(
            isActive: isActive,
            reduceMotion: reduceMotion,
            scenePhase: scenePhase
        )

        HStack(alignment: .top, spacing: 8) {
            statusIcon(isDone: isDone, isActive: isActive, animateActive: animateActive)
                .frame(width: 15, height: 15)
                .padding(.top, 1)

            Text(todo.content)
                .hcFont(.caption, weight: isActive ? .semibold : .regular)
                .foregroundStyle(isActive ? palette.textPrimary : palette.textSecondary)
                .strikethrough(isDone, color: palette.textMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, isActive ? 8 : 2)
        .padding(.vertical, isActive ? 5 : 2)
        .background {
            if isActive {
                RoundedRectangle(cornerRadius: HappyClawRadius.sm.value, style: .continuous)
                    .fill(palette.accent.opacity(palette.isDark ? 0.12 : 0.065))
                    .overlay(
                        RoundedRectangle(cornerRadius: HappyClawRadius.sm.value, style: .continuous)
                            .strokeBorder(
                                palette.accent.opacity(reduceMotion ? 0.18 : 0.26),
                                lineWidth: 0.5
                            )
                    )
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.accessibilityLabel(for: todo))
    }

    @ViewBuilder
    private func statusIcon(isDone: Bool, isActive: Bool, animateActive: Bool) -> some View {
        if isDone {
            Image(systemName: "checkmark.circle.fill")
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.success)
        } else if isActive {
            Image(systemName: "circle.dotted")
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.accent)
                .symbolEffect(.rotate, isActive: animateActive)
        } else {
            Image(systemName: "circle")
                .hcFont(.micro, weight: .medium)
                .foregroundStyle(palette.textMuted)
        }
    }

    static func icon(for status: String) -> String {
        switch status {
        case "completed": "checkmark.circle.fill"
        case "in_progress": "circle.dotted"
        default: "circle"
        }
    }

    static func accessibilityLabel(for todo: TodoItem) -> String {
        switch todo.status {
        case "completed": return "已完成：\(todo.content)"
        case "in_progress": return "进行中：\(todo.content)"
        default: return "待处理：\(todo.content)"
        }
    }
}
