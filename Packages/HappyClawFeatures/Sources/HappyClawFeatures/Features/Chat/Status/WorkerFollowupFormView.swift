import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

struct WorkerFollowupFormView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isInputFocused: Bool
    @State private var formState = WorkerFollowupFormState()

    let workItemId: String
    let isBusy: Bool
    var defaultOpen = false
    var compact = false
    var hideToggleWhenOpen = false
    var expandedBinding: Binding<Bool>?
    var onSubmitted: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 10) {
            if !formState.isExpanded || !hideToggleWhenOpen {
                Button {
                    HCHaptics.light()
                    setExpanded(!formState.isExpanded)
                } label: {
                    Label("引导 / 跟进", systemImage: formState.isExpanded ? "chevron.up" : "arrow.turn.down.right")
                        .hcFont(.caption, weight: .semibold)
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.accent)
                .disabled(formState.isSubmitting)
            }
            if formState.isExpanded {
                TextField("输入引导或跟进内容…", text: $formState.draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($isInputFocused)
                    .submitLabel(.send)
                    .onSubmit { submit(overrideSteer: formState.mode.isSteer) }
                    .onKeyPress(.escape) {
                        guard !formState.isSubmitting else { return .ignored }
                        setExpanded(false)
                        return .handled
                    }
                    .disabled(formState.isSubmitting)
                    .onChange(of: formState.draft) { _, _ in formState.errorMessage = nil }

                HStack(spacing: 8) {
                    Picker("发送方式", selection: Binding(
                        get: { formState.mode },
                        set: { formState.selectMode($0) }
                    )) {
                        ForEach(WorkerFollowupFormState.DeliveryMode.allCases, id: \.rawValue) { mode in
                            Text(mode.shortLabel).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 136)
                    Spacer(minLength: 0)
                    Button("取消") { setExpanded(false) }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.textSecondary)
                    Button(formState.mode.actionTitle) { submit() }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                        .disabled(!formState.canSubmit || isBusy)
                }
                .controlSize(compact ? .small : .regular)
                .disabled(formState.isSubmitting)

                if let error = formState.errorMessage ?? (formState.trimmedDraft.isEmpty ? nil : formState.validationError) {
                    Label(error, systemImage: "exclamationmark.circle")
                        .hcFont(.caption)
                        .foregroundStyle(palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: formState.isExpanded)
        .onChange(of: expandedBinding?.wrappedValue, initial: true) { _, expanded in
            if let expanded {
                if expanded != formState.isExpanded { setExpanded(expanded) }
            } else if defaultOpen {
                formState.open()
            }
        }
    }

    private func setExpanded(_ expanded: Bool) {
        if expanded {
            formState.open()
        } else {
            formState.collapseAndReset()
        }
        isInputFocused = expanded
        if expandedBinding?.wrappedValue != expanded { expandedBinding?.wrappedValue = expanded }
    }

    private func submit(overrideSteer: Bool? = nil) {
        guard !isBusy, let submission = formState.beginSubmission(overrideSteer: overrideSteer) else { return }
        HCHaptics.light()
        Task {
            let result = await scene.accountSession?.followupWorkItem(
                id: workItemId, message: submission.message, steer: submission.steer
            ) ?? .notSent
            switch result {
            case .succeeded:
                formState.finishSuccess()
                isInputFocused = false
                if expandedBinding?.wrappedValue == true { expandedBinding?.wrappedValue = false }
                onSubmitted?()
            case let .failed(message): formState.finishFailure(message)
            case .busy: formState.finishFailure("任务正在处理其他请求，请稍后再试")
            case .notSent: formState.finishFailure("跟进未发送，请检查连接后重试")
            }
        }
    }
}
