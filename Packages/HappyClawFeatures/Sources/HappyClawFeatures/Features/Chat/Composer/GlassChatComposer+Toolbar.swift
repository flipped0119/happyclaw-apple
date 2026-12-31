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
        let modelInkColor = palette.isDark ? palette.textPrimary.opacity(0.92) : palette.textSecondary
        let modelFont = (isCompactModel ? Font.caption : Font.subheadline).weight(.medium)
        // Quiet borderless model selector; adaptively switches to compact display names on narrow
        // screens via single-pass `HCFirstFittingLabel` while VoiceOver always announces the full name.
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
            .padding(.horizontal, isCompactModel ? 4 : 6)
            .frame(maxWidth: isCompactModel ? 112 : nil, alignment: .leading)
            .frame(minHeight: HCComposerHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(isCompactModel ? 0 : 1)
        .accessibilityLabel("选择模型：\(fullModelLabel)")
        .accessibilityIdentifier("chat-model-selector")

        if layout.showsEffortControl,
           let selection = scene.activeModelSelection,
           !selection.effortSwitchTargets.isEmpty {
            effortSelectorControl(selection: selection)
        }
    }

    // MARK: - Trailing Action Cluster

    func trailingActions(
        streaming: Bool,
        stopping: Bool,
        canSend: Bool,
        compact: Bool,
        layout: HCComposerToolbarPolicy.Layout
    ) -> some View {
        let showStop = layout.stopButtonStyle != .hidden
        let showSend = canSend || (HCPlatform.isMac && !(streaming || stopping))

        return HStack(spacing: 0) {
            // Follow-up mode while a reply runs: one labelled capsule that toggles 排队 ⇄ 插队
            // (was an unlabeled 30pt glyph behind a menu).
            if streaming || scene.composerFollowUpMode == .steer {
                followUpModeToggle
                    .transition(.hcComposerSwap(reduceMotion: reduceMotion))
            }

            // Primary & secondary run/send actions with explicit anti-mistap gap when both appear.
            // Idle voice/phone controls are intentionally omitted (FLP-463); when Shortcuts `.voiceAsk`
            // activates dictation, `ComposerVoiceStatusBar` exposes Cancel and Stop & Transcribe.
            HStack(spacing: layout.actionButtonSpacing) {
                if showStop {
                    stopActionButton(stopping: stopping, style: layout.stopButtonStyle)
                }
                if showSend {
                    sendActionButton(streaming: streaming, canSend: canSend, glyph: layout.sendButtonGlyph)
                }
            }
        }
        .animation(HCMotion.resolve(HCComposerMotion.swap, reduceMotion: reduceMotion), value: streaming)
        .animation(HCMotion.resolve(HCComposerMotion.swap, reduceMotion: reduceMotion), value: canSend)
    }

    private func stopActionButton(
        stopping: Bool,
        style: HCComposerToolbarPolicy.StopButtonStyle
    ) -> some View {
        let isSecondary = style == .secondaryOutlined
        return Button {
            HCHaptics.medium()
            Task { await scene.stopActiveSession() }
        } label: {
            Group {
                if stopping {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(isSecondary ? palette.warning : .white)
                } else {
                    Image(systemName: "stop.fill")
                        .hcScaledFont(size: isSecondary ? 11 : 12, weight: .bold)
                        .foregroundStyle(
                            isSecondary
                                ? palette.textSecondary
                                : (palette.isDark ? Color.black : Color.white)
                        )
                }
            }
            .frame(width: HCComposerMetrics.well, height: HCComposerMetrics.well)
            .background {
                if isSecondary {
                    Circle()
                        .fill(palette.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
                        .overlay(
                            Circle().strokeBorder(
                                stopping ? palette.warning.opacity(0.75) : palette.border.opacity(0.95),
                                lineWidth: 1.25
                            )
                        )
                } else {
                    Circle().fill(stopping ? palette.warning : palette.textPrimary)
                }
            }
            .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
            .contentShape(Circle())
        }
        .buttonStyle(HCComposerPressStyle())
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
            triggerSendDraft()
        } label: {
            Group {
                if scene.isSending {
                    ProgressView()
                        .controlSize(.small)
                        .tint(palette.onAccent)
                } else {
                    Image(systemName: glyph.systemImage)
                        .hcScaledFont(size: glyph == .steerBolt ? 15 : 17, weight: .bold)
                        .foregroundStyle(canSend ? palette.onAccent : palette.textMuted)
                        .hcSymbolReplace()
                }
            }
            .frame(width: HCComposerMetrics.well, height: HCComposerMetrics.well)
            .background(
                Circle()
                    .fill(canSend ? palette.accent : (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
            )
            .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
            .contentShape(Circle())
        }
        .buttonStyle(HCComposerPressStyle())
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
