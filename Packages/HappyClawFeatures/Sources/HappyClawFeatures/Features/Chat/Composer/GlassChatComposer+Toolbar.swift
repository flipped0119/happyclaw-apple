import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

extension GlassChatComposer {
    // MARK: - Model & Effort Selector

    @ViewBuilder
    func modelControl(layout: HCComposerToolbarPolicy.Layout) -> some View {
        let isCompactModel = layout.isCompactModelControl
        let fullModelLabel = activeModelLabel
        let compactModelLabel = HCModelDisplayNamePolicy.compactCandidate(for: fullModelLabel)
        let modelInkColor = palette.isDark ? palette.textPrimary.opacity(0.92) : palette.textPrimary
        let modelFont = (isCompactModel ? Font.caption : Font.footnote).weight(.medium)
        // Borderless high-contrast model selector; adaptively switches to compact display names on
        // narrow screens via single-pass `HCFirstFittingLabel` while VoiceOver announces the full name.
        Button {
            HCHaptics.light()
            // Mark modal presented synchronously BEFORE resigning focus so keyboard hide
            // cannot collapse the compact composer and unmount its sheet host.
            isComposerModalPresented.wrappedValue = true
            showModelPicker = true
            isComposerFocused.wrappedValue = false
        } label: {
            HStack(spacing: isCompactModel ? 3 : 4) {
                HCFirstFittingLabel(
                    fullText: fullModelLabel,
                    compactText: compactModelLabel,
                    font: modelFont,
                    color: modelInkColor
                )
                Image(systemName: "chevron.down")
                    .hcScaledFont(size: 9, weight: .semibold)
                    .foregroundStyle(palette.isDark ? palette.textSecondary : palette.textMuted)
                    .fixedSize()
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: isCompactModel ? 112 : nil, minHeight: HCComposerHitTarget.minimum, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .layoutPriority(0)
        .accessibilityLabel("选择模型：\(fullModelLabel)")
        .accessibilityIdentifier("chat-model-selector")

        if layout.showsEffortControl,
           let selection = scene.activeModelSelection,
           !selection.effortSwitchTargets.isEmpty {
            effortSelectorControl(selection: selection)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
    }

    // MARK: - Software-Keyboard-Only Dismiss Control

    #if canImport(UIKit)
    var dismissKeyboardToolbarButton: some View {
        Button {
            dismissKeyboardViaAccessibility()
        } label: {
            Image(systemName: "keyboard.chevron.compact.down")
                .hcScaledFont(size: 15, weight: .medium)
                .foregroundStyle(palette.textSecondary)
                .frame(minWidth: HCComposerHitTarget.minimum, minHeight: HCComposerHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
        .transition(.hcComposerSwap(reduceMotion: reduceMotion))
        .accessibilityLabel("收起键盘")
        .accessibilityIdentifier("chat-dismiss-keyboard-button")
    }
    #endif

    // MARK: - Trailing Action Cluster

    func trailingActions(
        streaming: Bool,
        stopping: Bool,
        canSend: Bool,
        compact: Bool,
        layout: HCComposerToolbarPolicy.Layout
    ) -> some View {
        let effectiveStopping = effectiveStoppingState(streaming: streaming, storeStopping: stopping)
        let showStop = layout.stopButtonStyle != .hidden || effectiveStopping
        let showSend = canSend || (HCPlatform.isMac && !(streaming || effectiveStopping))

        return HCGlassEffectGroup(spacing: 6) {
            HStack(spacing: 4) {
                // Follow-up mode while a reply runs: one labelled native glass capsule toggling 排队 ⇄ 插队.
                if streaming || scene.composerFollowUpMode == .steer {
                    followUpModeToggle
                        .transition(.hcComposerSwap(reduceMotion: reduceMotion))
                }

                // Primary & secondary run/send actions with explicit anti-mistap gap when both appear.
                // Idle voice/phone controls are intentionally omitted (FLP-463); when Shortcuts `.voiceAsk`
                // activates dictation, `ComposerVoiceStatusBar` exposes Cancel and Stop & Transcribe.
                HStack(spacing: layout.actionButtonSpacing) {
                    if showStop {
                        stopActionButton(streaming: streaming, stopping: effectiveStopping, style: layout.stopButtonStyle)
                    }
                    if showSend {
                        sendActionButton(streaming: streaming, canSend: canSend, glyph: layout.sendButtonGlyph)
                    }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(2)
        .animation(HCMotion.resolve(HCComposerMotion.swap, reduceMotion: reduceMotion), value: streaming)
        .animation(HCMotion.resolve(HCComposerMotion.swap, reduceMotion: reduceMotion), value: canSend)
    }

    private func stopActionButton(
        streaming: Bool,
        stopping: Bool,
        style: HCComposerToolbarPolicy.StopButtonStyle
    ) -> some View {
        let isSecondary = style == .secondaryOutlined
        return Button {
            _ = handleStopAction(streaming: streaming, storeStopping: stopping)
        } label: {
            Group {
                if stopping {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(palette.warning)
                } else {
                    Image(systemName: "stop.fill")
                        .hcScaledFont(size: isSecondary ? 11 : 12, weight: .bold)
                        .foregroundStyle(isSecondary ? palette.textSecondary : palette.danger)
                }
            }
            .frame(width: 22, height: 22)
        }
        .hcNativeGlassButtonStyle(
            prominent: false,
            tint: stopping ? palette.warning : (isSecondary ? nil : palette.danger),
            shape: .circle
        )
        .frame(minWidth: HCComposerHitTarget.minimum, minHeight: HCComposerHitTarget.minimum)
        .disabled(stopping)
        .transition(.hcComposerSwap(reduceMotion: reduceMotion))
        .accessibilityLabel(stopping ? "正在停止生成" : "停止生成")
    }

    private func sendActionButton(
        streaming: Bool,
        canSend: Bool,
        glyph: HCComposerToolbarPolicy.SendButtonGlyph
    ) -> some View {
        Button {
            handleTouchSendTap(streaming: streaming)
        } label: {
            Group {
                if scene.isSending {
                    ProgressView()
                        .controlSize(.small)
                        .tint(canSend ? palette.onAccent : palette.textMuted)
                } else {
                    Image(systemName: glyph.systemImage)
                        .hcScaledFont(size: glyph == .steerBolt ? 14 : 16, weight: .bold)
                        .foregroundStyle(canSend ? palette.onAccent : palette.textMuted)
                        .hcSymbolReplace()
                }
            }
            .frame(width: 22, height: 22)
        }
        .hcNativeGlassButtonStyle(
            prominent: canSend,
            tint: canSend ? palette.accent : nil,
            shape: .circle
        )
        .frame(minWidth: HCComposerHitTarget.minimum, minHeight: HCComposerHitTarget.minimum)
        .disabled(!canSend || scene.isSending)
        #if canImport(AppKit)
        .help("发送消息（⌘↩）")
        #endif
        .contextMenu {
            if streaming, canSend {
                Button { triggerSendDraft(mode: .steer) } label: { Label("插队发送（打断当前回复）", systemImage: "bolt.fill") }
                Button { triggerSendDraft(mode: .queue) } label: { Label("排队发送", systemImage: "text.line.last.and.arrowtriangle.forward") }
            }
        }
        .transition(.hcComposerSwap(reduceMotion: reduceMotion))
        .accessibilityLabel(
            streaming
                ? (glyph == .steerBolt ? "插队发送追问消息" : "发送追问消息")
                : "发送消息"
        )
        .accessibilityIdentifier("chat-send-button")
    }
}
