import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawSession

// MARK: - Standalone .mmd / .mermaid File Preview State

enum WorkspaceMermaidPreviewPhase: Equatable {
    case loading
    case loaded
    case failed(message: String, fallback: HCMermaidDisplayPolicy.DiagramFallback)

    static func resolve(
        hasDiagram: Bool,
        failure: HCMermaidRenderer.Failure?,
        hasStructure: Bool
    ) -> WorkspaceMermaidPreviewPhase {
        if hasDiagram { return .loaded }
        if let failure {
            return .failed(
                message: failure.message,
                fallback: HCMermaidDisplayPolicy.failureFallback(hasStructure: hasStructure)
            )
        }
        return .loading
    }
}

/// Native diagram preview for standalone `.mmd` / `.mermaid` workspace files and `send_file` attachments.
///
/// Reuses `HCMermaidRenderer` and `HCMermaidFullscreenZoomCanvas` (pinch/double-tap zoom on iOS/iPadOS,
/// magnification + zoom toolbar on macOS), with one-tap fullscreen, source copy, PNG save/share, and
/// graceful fallback to structural edges or numbered Mermaid source with retry on failure.
struct WorkspaceMermaidPreviewView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.displayScale) private var displayScale

    let source: String
    let title: String
    var renderer: HCMermaidRenderer = .shared

    @State private var retryState: (source: String, themeSignature: String, nonce: Int) = ("", "", 0)
    @State private var renderState: (key: RenderKey, outcome: RenderOutcome)?
    @State private var fullscreenRequest: HCMermaidFullscreenRequest?
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    private struct RenderKey: Equatable {
        let source: String
        let isDark: Bool
        let themeSignature: String
        let scale: CGFloat
        let retryNonce: Int
    }

    private enum RenderOutcome {
        case loaded(HCMermaidRenderedDiagram)
        case failed(HCMermaidRenderer.Failure)
    }

    private var effectiveRenderScale: CGFloat {
        #if canImport(UIKit)
        max(1.0, displayScale)
        #else
        WebKitMermaidRenderPage.density
        #endif
    }

    private func retryNonce(for themeSignature: String) -> Int {
        retryState.source == source && retryState.themeSignature == themeSignature ? retryState.nonce : 0
    }

    private var shareFileName: String {
        let base = ((title as NSString).lastPathComponent as NSString).deletingPathExtension
        let cleaned = base
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .filter { !$0.isNewline && $0 != "\0" }
        if !cleaned.isEmpty, cleaned != ".", cleaned != ".." { return cleaned }
        let key = HCMermaidParser.stableKey(for: source, prefix: "mermaid")
            .replacingOccurrences(of: ":", with: "-")
        return "HappyClaw-\(key)"
    }

    var body: some View {
        let theme = HCMermaidTheme.from(palette: palette)
        let parsed = HCMermaidParseMemo.parsed(source)
        let hasStructure = !parsed.edges.isEmpty
        let currentRetryNonce = retryNonce(for: theme.cacheSignature)
        let taskKey = RenderKey(
            source: source,
            isDark: palette.isDark,
            themeSignature: theme.cacheSignature,
            scale: effectiveRenderScale,
            retryNonce: currentRetryNonce
        )

        let cachedDiagram = renderer.cachedDiagram(
            source: source,
            theme: theme,
            maxWidth: HCMermaidRenderer.defaultMaxWidth,
            fontSize: HCMermaidRenderer.defaultFontSize,
            scale: effectiveRenderScale
        )
        let cachedFailure: HCMermaidRenderer.Failure? = currentRetryNonce > 0
            ? nil
            : renderer.cachedFailure(
                source: source,
                theme: theme,
                maxWidth: HCMermaidRenderer.defaultMaxWidth,
                fontSize: HCMermaidRenderer.defaultFontSize,
                scale: effectiveRenderScale
            )
        let currentOutcome: RenderOutcome? = renderState?.key == taskKey ? renderState?.outcome : nil
        let activeDiagram: HCMermaidRenderedDiagram? = {
            if case let .loaded(diagram) = currentOutcome { return diagram }
            return cachedDiagram
        }()
        let activeFailure: HCMermaidRenderer.Failure? = {
            if case let .failed(failure) = currentOutcome { return failure }
            return activeDiagram == nil ? cachedFailure : nil
        }()
        let phase = WorkspaceMermaidPreviewPhase.resolve(
            hasDiagram: activeDiagram != nil,
            failure: activeFailure,
            hasStructure: hasStructure
        )

        VStack(spacing: 0) {
            actionBar(
                parsed: parsed,
                activeDiagram: activeDiagram,
                themeSignature: theme.cacheSignature
            )

            Divider().overlay(palette.border.opacity(0.6))

            switch phase {
            case .loaded:
                if let activeDiagram {
                    HCMermaidFullscreenZoomCanvas(diagram: activeDiagram)
                        .background(palette.codeBackground)
                }
            case .failed(let message, let fallback):
                failureFallbackView(
                    message: message,
                    fallback: fallback,
                    parsed: parsed,
                    themeSignature: theme.cacheSignature
                )
            case .loading:
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("正在离线渲染 Mermaid 图表…")
                        .hcFont(.caption)
                        .foregroundStyle(palette.textMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.codeBackground)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: taskKey) {
            if taskKey.retryNonce == 0 {
                if let cachedDiagram {
                    if renderState?.key != taskKey {
                        renderState = (taskKey, .loaded(cachedDiagram))
                    }
                    return
                }
                if let cachedFailure {
                    if renderState?.key != taskKey {
                        renderState = (taskKey, .failed(cachedFailure))
                    }
                    return
                }
            }
            let capturedTheme = HCMermaidTheme.from(palette: palette)
            do {
                let diagram = try await renderer.render(
                    source: taskKey.source,
                    theme: capturedTheme,
                    maxWidth: HCMermaidRenderer.defaultMaxWidth,
                    fontSize: HCMermaidRenderer.defaultFontSize,
                    scale: taskKey.scale,
                    cancellable: true,
                    forceRetry: taskKey.retryNonce > 0
                )
                guard !Task.isCancelled else { return }
                renderState = (taskKey, .loaded(diagram))
            } catch is CancellationError {
                // Sheet dismissed or inputs changed.
            } catch let failure as HCMermaidRenderer.Failure {
                guard !Task.isCancelled else { return }
                renderState = (taskKey, .failed(failure))
            } catch {
                guard !Task.isCancelled else { return }
                renderState = (taskKey, .failed(.unavailable))
            }
        }
        .sheet(item: $fullscreenRequest) { request in
            HCMermaidFullscreenSheet(request: request, renderer: renderer)
                .id(request.id)
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            copied = false
        }
    }

    private func actionBar(
        parsed: HCMermaidParseMemo.Parsed,
        activeDiagram: HCMermaidRenderedDiagram?,
        themeSignature: String
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.accent)
            Text(HCMermaidDisplayPolicy.cardTitle(from: parsed.title))
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)

            Spacer(minLength: 4)

            if let activeDiagram {
                Button {
                    HCHaptics.light()
                    fullscreenRequest = HCMermaidFullscreenRequest(
                        source: source,
                        parsed: parsed,
                        initialMode: .diagram,
                        initialDiagram: activeDiagram,
                        initialThemeSignature: themeSignature
                    )
                } label: {
                    Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                        .hcFont(.micro, weight: .medium)
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 7)
                        .frame(minHeight: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("全屏查看 Mermaid 图表")

                if HCPhotoLibrarySaver.isSupported {
                    Button {
                        saveDiagramToPhotos(activeDiagram)
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .hcFont(.caption, weight: .semibold)
                            .foregroundStyle(palette.textSecondary)
                            .frame(minWidth: 32, minHeight: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("保存图表图片到相册")
                }

                ShareLink(
                    item: HCMermaidPNGTransfer(bitmap: activeDiagram.bitmap, suggestedName: shareFileName),
                    preview: SharePreview(title, image: activeDiagram.swiftUIImage)
                ) {
                    Image(systemName: "square.and.arrow.up")
                        .hcFont(.caption, weight: .semibold)
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 32, minHeight: 34)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("分享图表 PNG 图片")
            }

            Button {
                copySource()
            } label: {
                Label(copied ? "已复制" : "复制源码", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(copied ? palette.success : palette.textSecondary)
                    .fixedSize()
                    .padding(.horizontal, 6)
                    .frame(minHeight: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copied ? "已复制 Mermaid 源码" : "复制 Mermaid 源码")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(palette.surface)
    }

    private func failureFallbackView(
        message: String,
        fallback: HCMermaidDisplayPolicy.DiagramFallback,
        parsed: HCMermaidParseMemo.Parsed,
        themeSignature: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .hcFont(.caption, weight: .semibold)
                    .foregroundStyle(palette.warning)
                Text("图表渲染未完成：\(message)")
                    .hcFont(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Button {
                    HCHaptics.selection()
                    let next = retryNonce(for: themeSignature) + 1
                    retryState = (source, themeSignature, next)
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                        .hcFont(.micro, weight: .semibold)
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(palette.accentSoft))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("重试渲染 Mermaid 图表")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.surface.opacity(0.75))

            Divider().overlay(palette.border.opacity(0.6))

            switch fallback {
            case .structure:
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(parsed.edges) { edge in
                            HCMermaidEdgeRow(edge: edge)
                        }
                        if parsed.hasMoreEdges {
                            Label("关系已截断至前 \(HCMermaidParser.maxParsedEdges) 条，可切换「源码」查看完整定义。", systemImage: "info.circle")
                                .hcFont(.caption)
                                .foregroundStyle(palette.textMuted)
                                .padding(.top, 4)
                        }
                    }
                    .padding()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(palette.canvas)
            case .source:
                ScrollView {
                    NumberedCodeView(code: source, language: "mermaid")
                        .padding()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(palette.codeBackground)
            }
        }
    }

    private func copySource() {
        HCClipboard.copy(source)
        HCHaptics.success()
        copied = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    private func saveDiagramToPhotos(_ diagram: HCMermaidRenderedDiagram) {
        let saveKey = "workspace-mermaid:" + HCMermaidParser.stableKey(for: source, prefix: title)
        let bitmap = diagram.bitmap
        Task {
            await HCPhotoLibrarySaver.saveOnce(key: saveKey, toast: store.showToast) {
                let data = await OffMainWork.run(priority: .userInitiated) {
                    HCMermaidPNGCodec.encodePNG(bitmap.cgImage)
                }
                return (data, false)
            }
        }
    }
}
