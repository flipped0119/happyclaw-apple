import Foundation
import Observation
import SwiftUI
import HappyClawDesignTokens

// MARK: - 1. Native Sheet Close & Confirm Toolbar Actions (Adapted from Persona SheetActions.swift, MIT)

/// Consistent top-leading close action for every presented sheet.
/// Uses iOS 26 `Button(role: .close)` with primary ink so dark Liquid Glass bars keep legible contrast,
/// plus keyboard `Esc` dismissal.
public struct HCSheetClose: ToolbarContent {
    private let id: String, disabled: Bool, doneOnMac: Bool
    private let action: () -> Void

    /// `doneOnMac`: read-only sheets close with 完成 on macOS; sheets that discard input keep 取消.
    public init(id: String = "hc-sheet-close", disabled: Bool = false, doneOnMac: Bool = false, action: @escaping () -> Void) {
        (self.id, self.disabled, self.doneOnMac, self.action) = (id, disabled, doneOnMac, action)
    }

    public var body: some ToolbarContent {
        // A Mac 完成 is the sheet's default button (trailing, accent, Return); a hidden twin keeps Esc closing it.
        ToolbarItem(placement: isMacDone ? .confirmationAction : .cancellationAction) {
            closeButton
                .tint(isMacDone ? nil : Color.primary)
                .disabled(disabled)
                .keyboardShortcut(isMacDone ? .defaultAction : .cancelAction)
                .accessibilityIdentifier(id)
                .background { if isMacDone { Button("", action: action).keyboardShortcut(.cancelAction).disabled(disabled).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true) } }
        }
    }

    private var isMacDone: Bool { HCPlatform.isMac && doneOnMac }

    @ViewBuilder
    private var closeButton: some View {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        // Mac sheets use a worded Cancel button (System Settings, Xcode); an icon-only ✕ reads as an iPad leftover.
        Button(doneOnMac ? "完成" : "取消", role: doneOnMac ? nil : .cancel, action: action)
        #elseif compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            Button(role: .close, action: action) { xmark }
        } else {
            Button(action: action) { xmark }
        }
        #else
        Button(action: action) { xmark }
        #endif
    }

    private var xmark: some View {
        Image(systemName: "xmark")
            .hcScaledFont(size: 14, weight: .semibold)
            .foregroundStyle(Color.primary)
            .accessibilityLabel(Text("关闭"))
    }
}

/// Consistent top-trailing confirmation action for edit/create sheets with built-in busy spinner.
public struct HCSheetConfirm: ToolbarContent {
    private let title: String
    private let id: String
    private let disabled: Bool
    private let busy: Bool
    private let action: () -> Void

    public init(
        _ title: String = "完成",
        id: String = "hc-sheet-confirm",
        disabled: Bool = false,
        busy: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.id = id
        self.disabled = disabled
        self.busy = busy
        self.action = action
    }

    public var body: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            if busy {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityIdentifier(id)
            } else {
                Button(title, action: action)
                    .fontWeight(.semibold)
                    .disabled(disabled)
                    .accessibilityIdentifier(id)
            }
        }
    }
}

// MARK: - 2. FIFO Confirmation Queue (Adapted from Persona PhoneConfirmations.swift, MIT)

public struct HCConfirmationItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let message: String
    public let confirmLabel: String
    public let isDestructive: Bool

    public init(
        id: UUID = UUID(),
        title: String,
        message: String,
        confirmLabel: String = "确认",
        isDestructive: Bool = false
    ) {
        self.id = id
        self.title = title
        self.message = message
        self.confirmLabel = confirmLabel
        self.isDestructive = isDestructive
    }
}

/// Presents async confirmations strictly one at a time so concurrent prompts never overwrite each other.
@MainActor
@Observable
public final class HCConfirmationQueue {
    public private(set) var current: HCConfirmationItem?
    @ObservationIgnored private var waiting: [HCConfirmationItem] = []
    @ObservationIgnored private var continuations: [UUID: CheckedContinuation<Bool, Never>] = [:]

    public init() {}

    public var queuedCount: Int { waiting.count }

    public func ask(
        title: String,
        message: String,
        confirmLabel: String = "确认",
        isDestructive: Bool = false
    ) async -> Bool {
        await withCheckedContinuation { cont in
            let item = HCConfirmationItem(
                title: title,
                message: message,
                confirmLabel: confirmLabel,
                isDestructive: isDestructive
            )
            continuations[item.id] = cont
            if current == nil {
                current = item
            } else {
                waiting.append(item)
            }
        }
    }

    public func answer(_ id: UUID, allow: Bool) {
        guard let cont = continuations.removeValue(forKey: id) else { return }
        waiting.removeAll { $0.id == id }
        if current?.id == id {
            current = waiting.isEmpty ? nil : waiting.removeFirst()
        }
        cont.resume(returning: allow)
    }

    public func denyAll() {
        let pending = continuations
        continuations = [:]
        waiting = []
        current = nil
        for cont in pending.values {
            cont.resume(returning: false)
        }
    }
}

// MARK: - 3. Flagship Agent Question / Approval Card (Adapted from Persona ApprovalCard.swift, MIT)

public struct HCApprovalQuestion: Identifiable, Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case single
        case multiple
    }

    public struct Choice: Hashable, Sendable {
        public var label: String
        public var detail: String?
        public var tag: String?
        public var isEnabled: Bool

        public init(_ label: String, detail: String? = nil, tag: String? = nil, isEnabled: Bool = true) {
            self.label = label
            self.detail = detail
            self.tag = tag
            self.isEnabled = isEnabled
        }
    }

    public var id: String
    public var prompt: String
    public var kind: Kind
    public var choices: [Choice]
    public var eyebrow: String?
    public var allowsCustom: Bool

    public init(
        id: String? = nil,
        prompt: String,
        kind: Kind = .single,
        choices: [Choice],
        eyebrow: String? = nil,
        allowsCustom: Bool = true
    ) {
        self.id = id ?? prompt
        self.prompt = prompt
        self.kind = kind
        self.choices = choices
        self.eyebrow = eyebrow
        self.allowsCustom = allowsCustom
    }
}

public struct HCApprovalAnswers: Sendable, Equatable {
    public var picks: [Int: [Int]] = [:]
    public var custom: [Int: String] = [:]

    public init(picks: [Int: [Int]] = [:], custom: [Int: String] = [:]) {
        self.picks = picks
        self.custom = custom
    }

    public func hasAnswer(for questionIndex: Int) -> Bool {
        !(picks[questionIndex] ?? []).isEmpty
            || !(custom[questionIndex] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public mutating func toggle(_ optionIndex: Int, in questionIndex: Int, kind: HCApprovalQuestion.Kind) {
        let current = picks[questionIndex] ?? []
        switch kind {
        case .single:
            picks[questionIndex] = [optionIndex]
            custom[questionIndex] = ""
        case .multiple:
            picks[questionIndex] = current.contains(optionIndex)
                ? current.filter { $0 != optionIndex }
                : current + [optionIndex]
        }
    }

    public func formattedResponse(for questions: [HCApprovalQuestion]) -> String {
        var lines: [String] = []
        for (idx, q) in questions.enumerated() {
            var parts: [String] = []
            for picked in (picks[idx] ?? []).sorted() where picked < q.choices.count {
                parts.append(q.choices[picked].label)
            }
            let freeText = (custom[idx] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !freeText.isEmpty {
                parts.append(freeText)
            }
            guard !parts.isEmpty else { continue }
            if questions.count == 1 {
                lines.append(parts.joined(separator: "、"))
            } else {
                lines.append("\(q.prompt)：\(parts.joined(separator: "、"))")
            }
        }
        return lines.joined(separator: "\n")
    }
}

public struct HCApprovalCard: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let questions: [HCApprovalQuestion]
    let onSubmit: @MainActor (String) async -> Bool

    @State private var answers = HCApprovalAnswers()
    @State private var currentIndex = 0
    @State private var submitted = false
    @State private var submitting = false
    @State private var submitFailed = false

    public init(questions: [HCApprovalQuestion], onSubmit: @escaping @MainActor (String) async -> Bool) {
        self.questions = questions
        self.onSubmit = onSubmit
    }

    private var activeQuestion: HCApprovalQuestion? {
        guard currentIndex >= 0, currentIndex < questions.count else { return nil }
        return questions[currentIndex]
    }

    private var allAnswered: Bool {
        !questions.isEmpty && questions.indices.allSatisfy { answers.hasAnswer(for: $0) }
    }

    public var body: some View {
        if let question = activeQuestion {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "questionmark.circle.fill")
                        .foregroundStyle(palette.accent)
                    Text(question.eyebrow ?? "需要你的确认")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                    Spacer()
                    if questions.count > 1 {
                        Text("\(currentIndex + 1) / \(questions.count)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(palette.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(palette.surface))
                    }
                }

                Text(question.prompt)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)

                VStack(spacing: 8) {
                    ForEach(Array(question.choices.enumerated()), id: \.offset) { idx, choice in
                        let isPicked = (answers.picks[currentIndex] ?? []).contains(idx)
                        Button {
                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) { answers.toggle(idx, in: currentIndex, kind: question.kind) }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: iconName(kind: question.kind, selected: isPicked))
                                    .hcScaledFont(size: 16, weight: .semibold)
                                    .foregroundStyle(isPicked ? palette.accent : palette.textMuted)
                                    .padding(.top, 1)

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(choice.label)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(palette.textPrimary)
                                            .multilineTextAlignment(.leading)
                                        if let tag = choice.tag, !tag.isEmpty {
                                            Text(tag)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(palette.accent)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(palette.accentSoft))
                                        }
                                    }
                                    if let detail = choice.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.caption)
                                            .foregroundStyle(palette.textSecondary)
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(isPicked ? palette.accentSoft.opacity(0.65) : palette.surface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(
                                                isPicked ? palette.accent.opacity(0.6) : palette.border.opacity(0.75),
                                                lineWidth: isPicked ? 1.2 : 0.75
                                            )
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(!choice.isEnabled || submitted || submitting)
                    }
                }

                if question.allowsCustom {
                    TextField(
                        "或输入其他补充回答…",
                        text: Binding(
                            get: { answers.custom[currentIndex] ?? "" },
                            set: { newValue in
                                answers.custom[currentIndex] = newValue
                                if question.kind == .single && !newValue.trimmingCharacters(in: .whitespaces).isEmpty {
                                    answers.picks[currentIndex] = []
                                }
                            }
                        )
                    )
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(palette.surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.75)
                            )
                    )
                    .disabled(submitted || submitting)
                }

                HStack(spacing: 10) {
                    if currentIndex > 0 {
                        Button("上一题") {
                            withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) { currentIndex -= 1 }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Spacer()

                    if currentIndex < questions.count - 1 {
                        Button("下一题") {
                            withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) { currentIndex += 1 }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!answers.hasAnswer(for: currentIndex))
                    } else {
                        Button(submitted ? "已提交" : (submitting ? "提交中…" : (submitFailed ? "失败，重试回答" : "发送回答"))) {
                            let response = answers.formattedResponse(for: questions)
                            guard !response.isEmpty else { return }
                            guard !submitting else { return }
                            submitting = true
                            submitFailed = false
                            Task { @MainActor in
                                submitted = await onSubmit(response)
                                submitFailed = !submitted
                                submitting = false
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(submitted || submitting || !allAnswered)
                    }
                }
            }
            .padding(14)
            .hcPaperCard(cornerRadius: 16)
            // Ticks on option picks only: typing a custom answer must not buzz per keystroke (RFC-0003 P1-6).
            .onChange(of: answers.picks) { _, _ in HCHaptics.selection() }
        }
    }

    private func iconName(kind: HCApprovalQuestion.Kind, selected: Bool) -> String {
        switch kind {
        case .single:
            return selected ? "largecircle.fill.circle" : "circle"
        case .multiple:
            return selected ? "checkmark.square.fill" : "square"
        }
    }
}

// MARK: - 4. Subagent & Workflow Task Progress Rows (Adapted from Persona TaskRows.swift, MIT)

public struct HCTaskItem: Identifiable, Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case pending(step: Int)
        case running(step: Int)
        case completed
        case failed
    }

    public struct Detail: Hashable, Sendable {
        public var label: String
        public var meta: String

        public init(_ label: String, meta: String) {
            self.label = label
            self.meta = meta
        }
    }

    public struct Phase: Hashable, Sendable, Identifiable {
        public var id: String { "\(title)::\(state)" }
        public var title: String
        public var detail: String?
        public var state: String

        public init(title: String, detail: String? = nil, state: String) {
            self.title = title
            self.detail = detail
            self.state = state
        }
    }

    public var id: String
    public var title: String
    public var subtitle: String?
    public var footnote: String?
    public var badge: String?
    public var status: Status
    public var progress: Double?
    public var phases: [Phase]
    public var details: [Detail]

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        footnote: String? = nil,
        badge: String? = nil,
        status: Status,
        progress: Double? = nil,
        phases: [Phase] = [],
        details: [Detail] = []
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.footnote = footnote
        self.badge = badge
        self.status = status
        self.progress = progress
        self.phases = phases
        self.details = details
    }
}

public struct HCTaskRows: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tasks: [HCTaskItem]
    let onRetry: ((HCTaskItem) -> Void)?
    @State private var expandedIds: Set<String> = []

    public init(_ tasks: [HCTaskItem], onRetry: ((HCTaskItem) -> Void)? = nil) {
        self.tasks = tasks
        self.onRetry = onRetry
    }

    public var body: some View {
        // One grouped surface with hairline separators (was a stack of separate cards).
        VStack(spacing: 0) {
            ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                let isOpen = expandedIds.contains(task.id)
                let hasExpandableContent = !task.details.isEmpty || !task.phases.isEmpty
                VStack(alignment: .leading, spacing: 0) {
                    if let progress = task.progress {
                        GeometryReader { geo in
                            Rectangle()
                                .fill(progressColor(for: task.status))
                                .frame(width: geo.size.width * max(0.04, min(1.0, progress)))
                                .animation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion), value: progress)
                        }
                        .frame(height: 2.5)
                        .background(palette.border.opacity(0.35))
                    }

                    Button {
                        guard hasExpandableContent else { return }
                        HCHaptics.selection()
                        withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                            if isOpen {
                                expandedIds.remove(task.id)
                            } else {
                                expandedIds.insert(task.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            statusIndicator(task.status)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(task.title)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let subtitle = task.subtitle, !subtitle.isEmpty, !Self.repeats(title: task.title, subtitle: subtitle) {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundStyle(palette.textSecondary)
                                        .lineLimit(2)
                                }
                                if let footnote = task.footnote, !footnote.isEmpty {
                                    Text(footnote)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(palette.textMuted)
                                        .lineLimit(1)
                                }
                            }

                            Spacer(minLength: 6)

                            if let badge = task.badge, !badge.isEmpty {
                                Text(badge)
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(palette.textSecondary)
                            }

                            if case .failed = task.status { statusPill(for: task) }

                            if hasExpandableContent {
                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(palette.textMuted)
                                    .rotationEffect(.degrees(isOpen ? 180 : 0))
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HCTactileButtonStyle(.card))

                    if !task.phases.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(task.phases) { phase in
                                    phaseChip(phase)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.bottom, isOpen ? 8 : 10)
                        }
                    }

                    if isOpen && !task.details.isEmpty {
                        Divider()
                            .padding(.horizontal, 12)
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(task.details, id: \.self) { detail in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(detail.label)
                                        .font(.caption)
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(2)
                                    Spacer(minLength: 8)
                                    Text(detail.meta)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(palette.textMuted)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                    }
                }
                if index < tasks.count - 1 {
                    Divider().overlay(palette.border.opacity(0.5)).padding(.leading, 42)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .hcPaperCard(cornerRadius: 16)
    }

    /// A subtitle that only restates the (truncated) title, e.g. the command repeated.
    static func repeats(title: String, subtitle: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "…", with: "")
        let head = String(t.prefix(24))
        return !head.isEmpty && subtitle.hasPrefix(head)
    }

    private func progressColor(for status: HCTaskItem.Status) -> Color {
        switch status {
        case .completed: return palette.success
        case .failed: return palette.danger
        case .running: return palette.accent
        case .pending: return palette.textMuted
        }
    }

    private func phaseChip(_ phase: HCTaskItem.Phase) -> some View {
        let lower = phase.state.lowercased()
        let isDone = lower == "completed" || lower == "done" || lower == "ok"
        let isRunning = lower == "running" || lower == "active" || lower == "in_progress"
        let isFailed = lower == "failed" || lower == "error" || lower == "stopped"
        let fg: Color = isDone ? palette.success : (isFailed ? palette.danger : (isRunning ? palette.accent : palette.textMuted))
        let icon: String = isDone ? "checkmark.circle.fill" : (isFailed ? "xmark.circle.fill" : (isRunning ? "sparkle" : "circle.dotted"))
        return HStack(spacing: 4) {
            Image(systemName: icon)
                .hcScaledFont(size: 10, weight: .semibold)
                .foregroundStyle(fg)
                .hcSymbolPulse(isActive: isRunning)
            Text(phase.title)
                .font(.caption2.weight(isRunning ? .semibold : .medium))
                .foregroundStyle(isRunning ? palette.textPrimary : palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(isRunning ? palette.accentSoft : palette.surface)
                .overlay(Capsule().strokeBorder(fg.opacity(isRunning ? 0.45 : 0.22), lineWidth: 0.7))
        )
    }

    @ViewBuilder
    private func statusIndicator(_ status: HCTaskItem.Status) -> some View {
        switch status {
        case let .pending(step):
            ZStack {
                Circle()
                    .strokeBorder(palette.border, lineWidth: 1.5)
                    .frame(width: 22, height: 22)
                Text("\(step)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(palette.textMuted)
            }
        case .running:
            Image(systemName: "circle.dotted")
                .hcFont(.body, weight: .semibold)
                .foregroundStyle(palette.accent)
                .symbolEffect(.rotate, isActive: !reduceMotion)
                .frame(width: 22, height: 22)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .hcScaledFont(size: 19)
                .foregroundStyle(palette.success)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .hcScaledFont(size: 19)
                .foregroundStyle(palette.danger)
        }
    }

    @ViewBuilder
    private func statusPill(for task: HCTaskItem) -> some View {
        switch task.status {
        case .pending:
            HCStatusBadge("排队中", tone: .neutral)
        case .running:
            HCStatusBadge("运行中", tone: .accent, showDot: true)
        case .completed:
            HCStatusBadge("已完成", tone: .success)
        case .failed:
            if let onRetry {
                Button {
                    onRetry(task)
                } label: {
                    HCStatusBadge("重试", tone: .danger)
                }
                .buttonStyle(.plain)
            } else {
                HCStatusBadge("失败", tone: .danger)
            }
        }
    }
}

// MARK: - 5. Semantic Toast Capsule (Adapted from Persona Toasts.swift, MIT)

public enum HCToastStyle: Sendable, Equatable {
    case info
    case success
    case error
}

public struct HCToastCapsule: View {
    @Environment(\.hcPalette) private var palette
    let message: String
    let style: HCToastStyle
    let actionTitle: String?
    let onAction: (() -> Void)?
    let onDismiss: () -> Void

    public init(
        message: String,
        style: HCToastStyle = .success,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil,
        onDismiss: @escaping () -> Void = {}
    ) {
        self.message = message
        self.style = style
        self.actionTitle = actionTitle
        self.onAction = onAction
        self.onDismiss = onDismiss
    }

    private var iconName: String {
        switch style {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch style {
        case .info: return palette.accent
        case .success: return palette.success
        case .error: return palette.danger
        }
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(iconColor)

            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)

            if let actionTitle, let onAction {
                Button {
                    onAction()
                    onDismiss()
                } label: {
                    Text(actionTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .frame(minWidth: 44, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, actionTitle == nil ? 10 : 4)
        .hcLiquidGlass(in: Capsule(), interactive: false)
        .onTapGesture { onDismiss() }
    }
}
