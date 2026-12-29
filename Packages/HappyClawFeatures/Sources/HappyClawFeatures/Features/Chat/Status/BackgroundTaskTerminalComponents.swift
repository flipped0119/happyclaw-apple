import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawKit

struct BackgroundTaskCommandView: View {
    @Environment(\.hcPalette) private var palette
    let command: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    HCHaptics.selection()
                    expanded.toggle()
                } label: {
                    Label("执行命令", systemImage: expanded ? "chevron.down" : "chevron.right")
                        .hcFont(.caption, weight: .semibold)
                }
                Spacer()
                TerminalCopyButton(text: command, label: "复制命令")
            }
            .buttonStyle(.plain)
            if expanded {
                ViewThatFits(in: .vertical) {
                    preview.fixedSize(horizontal: false, vertical: true)
                    ScrollView { preview }
                }
                .frame(maxHeight: 176, alignment: .top)
            } else {
                preview.lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .hcPaperCard(cornerRadius: 14)
    }

    private var preview: some View {
        Text(verbatim: command)
            .hcFont(.caption, design: .monospaced)
            .foregroundStyle(palette.textPrimary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TerminalCopyButton: View {
    let text: String
    let label: String
    @State private var feedback: UUID?

    var body: some View {
        Button {
            HCClipboard.copy(text)
            HCHaptics.selection()
            feedback = UUID()
        } label: {
            Label(feedback == nil ? label : "已复制", systemImage: feedback == nil ? "doc.on.doc" : "checkmark")
                .labelStyle(.iconOnly)
                .frame(minWidth: 30, minHeight: 30)
        }
        .disabled(text.isEmpty)
        .task(id: feedback) {
            guard feedback != nil else { return }
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            feedback = nil
        }
    }
}

struct BackgroundTaskTerminalToolbar: View {
    @Environment(\.hcPalette) private var palette
    let output: HCTerminalSanitizedOutput
    let running: Bool
    let follow: HCTerminalFollowState
    let canRefresh: Bool
    @Binding var wrapLines: Bool
    let refresh: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { status.fixedSize(); Spacer(); controls.fixedSize() }
            VStack(alignment: .leading) { status; controls }
        }
        .hcFont(.caption)
        .foregroundStyle(palette.textSecondary)
    }

    private var status: some View {
        HStack(spacing: 6) {
            if running {
                ProgressView().controlSize(.small).fixedSize().accessibilityLabel("运行中")
            }
            Text("\(output.lineCount) 行").monospacedDigit()
            if running, let changed = follow.lastOutputChangedAt {
                TimelineView(.periodic(from: changed, by: 15)) { context in
                    if let quiet = HCTerminalOutputPolicy.formatQuietDuration(
                        quietSeconds: context.date.timeIntervalSince(changed)
                    ) {
                        Text(quiet).foregroundStyle(palette.warning)
                    }
                }
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button {
                HCHaptics.selection()
                wrapLines.toggle()
            } label: {
                Image(systemName: "text.alignleft")
                    .foregroundStyle(wrapLines ? palette.accent : palette.textMuted)
                    .frame(minWidth: 30, minHeight: 30)
                    .background(palette.accent.opacity(wrapLines ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("自动换行")
            .accessibilityValue(wrapLines ? "已开启" : "已关闭")
            TerminalCopyButton(text: output.text, label: "复制输出")
            if canRefresh {
                Button(action: refresh) {
                    Group {
                        if follow.isManualRefreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .frame(minWidth: 30, minHeight: 30)
                }
                .accessibilityLabel("刷新输出")
                .disabled(follow.isManualRefreshing)
            }
        }
        .buttonStyle(.plain)
    }
}

struct BackgroundTaskTerminalPane: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let text: String
    let wrapLines: Bool
    @Binding var follow: HCTerminalFollowState
    @State private var userScrolling = false
    @Namespace private var bottom

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(wrapLines ? .vertical : [.vertical, .horizontal]) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: text.isEmpty ? "暂无输出" : text)
                        .hcFont(.caption, design: .monospaced)
                        .fixedSize(horizontal: !wrapLines, vertical: true)
                        .foregroundStyle(text.isEmpty ? palette.textMuted : palette.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    Color.clear.frame(height: 1).id(bottom)
                }
            }
            .defaultScrollAnchor(.bottomLeading, for: .initialOffset)
            .onScrollPhaseChange { _, phase in
                userScrolling = phase == .interacting || phase == .decelerating || phase == .tracking
            }
            .onScrollGeometryChange(for: Double.self) { geometry in
                Double(geometry.contentSize.height - geometry.visibleRect.maxY)
            } action: { _, distance in
                follow.scroll(distanceFromBottomPt: distance, userInitiated: userScrolling)
            }
            .onChange(of: text) {
                if follow.isFollowingBottom { proxy.scrollTo(bottom, anchor: .bottomLeading) }
            }
            .onChange(of: wrapLines) {
                if follow.isFollowingBottom { proxy.scrollTo(bottom, anchor: .bottomLeading) }
            }
            .overlay(alignment: .bottomTrailing) {
                if !text.isEmpty && !follow.isFollowingBottom {
                    Button {
                        HCHaptics.selection()
                        userScrolling = false
                        follow.jumpToBottom()
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            proxy.scrollTo(bottom, anchor: .bottomLeading)
                        }
                    } label: {
                        Label("回到最新", systemImage: "arrow.down")
                            .hcFont(.caption, weight: .semibold)
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hcLiquidGlass(in: Capsule(), interactive: true)
                    .padding(10)
                }
            }
            .hcPaperCard(cornerRadius: 14)
        }
    }
}
