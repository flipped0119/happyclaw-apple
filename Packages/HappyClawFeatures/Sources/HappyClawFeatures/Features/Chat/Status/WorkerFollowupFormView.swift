import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

struct WorkerFollowupFormView: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isInputFocused: Bool
    @State private var localFormState = WorkerFollowupFormState()

    let workItemId: String
    let isBusy: Bool
    var defaultOpen = false
    var compact = false
    var hideToggleWhenOpen = false
    var poolBinding: Binding<WorkerFollowupDraftPool>?
    var expandedBinding: Binding<Bool>?
    var onSubmitted: (() -> Void)?

    private var stateBinding: Binding<WorkerFollowupFormState> {
        if let poolBinding {
            return Binding(
                get: { poolBinding.wrappedValue[workItemId] },
                set: { poolBinding.wrappedValue[workItemId] = $0 }
            )
        }
        return $localFormState
    }

    private var formState: WorkerFollowupFormState {
        get { stateBinding.wrappedValue }
        nonmutating set { stateBinding.wrappedValue = newValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 10) {
            if !formState.isExpanded || !hideToggleWhenOpen {
                Button {
                    HCHaptics.light()
                    if formState.isExpanded {
                        collapsePreservingDraft()
                    } else {
                        expandForm()
                    }
                } label: {
                    Label("引导 / 跟进", systemImage: formState.isExpanded ? "chevron.up" : "arrow.turn.down.right")
                        .hcFont(.caption, weight: .semibold)
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.accent)
                .disabled(formState.isSubmitting)
            }
            if formState.isExpanded {
                TextField("输入引导或跟进内容…", text: stateBinding.draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($isInputFocused)
                    .submitLabel(.send)
                    .onSubmit { submit(overrideSteer: formState.mode.isSteer) }
                    .onKeyPress(.escape) {
                        guard !formState.isSubmitting else { return .ignored }
                        cancelAndResetForm()
                        return .handled
                    }
                    .disabled(formState.isSubmitting)
                    .onChange(of: formState.draft) { _, _ in
                        if formState.errorMessage != nil { formState.errorMessage = nil }
                    }

                HStack(spacing: 8) {
                    Picker("发送方式", selection: Binding(
                        get: { formState.mode },
                        set: { mode in
                            var updated = formState
                            updated.selectMode(mode)
                            formState = updated
                        }
                    )) {
                        ForEach(WorkerFollowupFormState.DeliveryMode.allCases, id: \.rawValue) { mode in
                            Text(mode.shortLabel).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 136)
                    Spacer(minLength: 0)
                    Button("取消") { cancelAndResetForm() }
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
                if expanded != formState.isExpanded {
                    if expanded {
                        expandForm()
                    } else {
                        collapsePreservingDraft()
                    }
                }
            } else if defaultOpen {
                var updated = formState
                updated.open()
                formState = updated
            }
        }
    }

    private func expandForm() {
        if let poolBinding {
            poolBinding.wrappedValue.activate(workItemId)
        } else {
            var updated = formState
            updated.open()
            formState = updated
        }
        isInputFocused = true
        if expandedBinding?.wrappedValue != true { expandedBinding?.wrappedValue = true }
    }

    private func collapsePreservingDraft() {
        if let poolBinding {
            poolBinding.wrappedValue.collapse(workItemId)
        } else {
            var updated = formState
            updated.collapse()
            formState = updated
        }
        isInputFocused = false
        if expandedBinding?.wrappedValue == true { expandedBinding?.wrappedValue = false }
    }

    private func cancelAndResetForm() {
        if let poolBinding {
            poolBinding.wrappedValue.cancelAndReset(workItemId)
        } else {
            var updated = formState
            updated.collapseAndReset()
            formState = updated
        }
        isInputFocused = false
        if expandedBinding?.wrappedValue == true { expandedBinding?.wrappedValue = false }
    }

    private func submit(overrideSteer: Bool? = nil) {
        guard !isBusy else { return }
        if let poolBinding {
            guard let receipt = poolBinding.wrappedValue.beginSubmission(for: workItemId, overrideSteer: overrideSteer) else {
                return
            }
            HCHaptics.light()
            Task {
                let result = await scene.accountSession?.followupWorkItem(
                    id: workItemId, message: receipt.message, steer: receipt.steer
                ) ?? .notSent
                let succeeded: Bool
                let failureMessage: String?
                switch result {
                case .succeeded:
                    succeeded = true
                    failureMessage = nil
                case let .failed(message):
                    succeeded = false
                    failureMessage = message
                case .busy:
                    succeeded = false
                    failureMessage = "任务正在处理其他请求，请稍后再试"
                case .notSent:
                    succeeded = false
                    failureMessage = "跟进未发送，请检查连接后重试"
                }
                let applied = poolBinding.wrappedValue.finishSubmission(
                    receipt,
                    succeeded: succeeded,
                    failureMessage: failureMessage
                )
                if applied && succeeded {
                    isInputFocused = false
                    if expandedBinding?.wrappedValue == true { expandedBinding?.wrappedValue = false }
                    onSubmitted?()
                }
            }
            return
        }

        var starting = formState
        guard let submission = starting.beginSubmission(overrideSteer: overrideSteer) else {
            formState = starting
            return
        }
        formState = starting
        HCHaptics.light()
        Task {
            let result = await scene.accountSession?.followupWorkItem(
                id: workItemId, message: submission.message, steer: submission.steer
            ) ?? .notSent
            var finished = formState
            switch result {
            case .succeeded:
                finished.finishSuccess()
                formState = finished
                isInputFocused = false
                if expandedBinding?.wrappedValue == true { expandedBinding?.wrappedValue = false }
                onSubmitted?()
            case let .failed(message):
                finished.finishFailure(message)
                formState = finished
            case .busy:
                finished.finishFailure("任务正在处理其他请求，请稍后再试")
                formState = finished
            case .notSent:
                finished.finishFailure("跟进未发送，请检查连接后重试")
                formState = finished
            }
        }
    }
}
