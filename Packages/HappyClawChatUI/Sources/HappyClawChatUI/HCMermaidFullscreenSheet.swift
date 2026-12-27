import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawSession

// MARK: - Fullscreen Mermaid Sheet

public struct HCMermaidFullscreenSheet: View {
    @Environment(\.chatUIHost) private var chatUIHost
    @Environment(\.hcPalette) private var palette
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dismiss) private var dismiss

    public let request: HCMermaidFullscreenRequest
    public var renderer: HCMermaidRenderer = .shared

    @State private var mode: HCMermaidDisplayMode
    @State private var retryState: (themeSignature: String, nonce: Int) = ("", 0)
    @State private var renderState: (key: FullscreenRenderKey, outcome: RenderOutcome)?
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    private func retryNonce(for themeSignature: String) -> Int {
        retryState.themeSignature == themeSignature ? retryState.nonce : 0
    }

    private struct FullscreenRenderKey: Equatable {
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

    public init(request: HCMermaidFullscreenRequest, renderer: HCMermaidRenderer = .shared) {
        self.request = request
        self.renderer = renderer
        let hasStructure = !request.parsed.edges.isEmpty
        if request.initialMode == .structure && !hasStructure {
            _mode = State(initialValue: .diagram)
        } else {
            _mode = State(initialValue: request.initialMode)
        }
    }

    private var hasStructure: Bool { !request.parsed.edges.isEmpty }

    private var effectiveRenderScale: CGFloat {
        #if canImport(UIKit)
        max(1.0, displayScale)
        #else
        WebKitMermaidRenderPage.density
        #endif
    }

    private var structureSegmentLabel: String {
        request.parsed.hasMoreEdges
            ? "结构（\(request.parsed.edges.count)+）"
            : "结构（\(request.parsed.edges.count)）"
    }

    private var shareFileName: String {
        let key = HCMermaidParser.stableKey(for: request.source, prefix: "mermaid")
            .replacingOccurrences(of: ":", with: "-")
        return "HappyClaw-\(key)"
    }

    public var body: some View {
        let theme = HCMermaidTheme.from(palette: palette)
        let currentRetryNonce = retryNonce(for: theme.cacheSignature)
        let taskKey = FullscreenRenderKey(
            source: request.source,
            isDark: palette.isDark,
            themeSignature: theme.cacheSignature,
            scale: effectiveRenderScale,
            retryNonce: currentRetryNonce
        )
        let matchingInitial: HCMermaidRenderedDiagram? =
            request.initialThemeSignature == theme.cacheSignature
                && request.initialDiagram.map { abs($0.scale - effectiveRenderScale) <= 0.05 } == true
            ? request.initialDiagram
            : nil
        let cached = renderer.cachedDiagram(
            source: request.source,
            theme: theme,
            maxWidth: HCMermaidRenderer.defaultMaxWidth,
            fontSize: HCMermaidRenderer.defaultFontSize,
            scale: effectiveRenderScale
        )
        let cachedFailure: HCMermaidRenderer.Failure? = currentRetryNonce > 0
            ? nil
            : renderer.cachedFailure(
                source: request.source,
                theme: theme,
                maxWidth: HCMermaidRenderer.defaultMaxWidth,
                fontSize: HCMermaidRenderer.defaultFontSize,
                scale: effectiveRenderScale
            )
        let currentOutcome: RenderOutcome? = renderState?.key == taskKey ? renderState?.outcome : nil
        let activeDiagram: HCMermaidRenderedDiagram? = {
            if case let .loaded(diagram) = currentOutcome { return diagram }
            return cached ?? matchingInitial
        }()
        let activeFailure: HCMermaidRenderer.Failure? = {
            if case let .failed(failure) = currentOutcome { return failure }
            return activeDiagram == nil ? cachedFailure : nil
        }()

        NavigationStack {
            VStack(spacing: 0) {
                Picker("预览模式", selection: $mode) {
                    Text("图表").tag(HCMermaidDisplayMode.diagram)
                    if hasStructure {
                        Text(structureSegmentLabel).tag(HCMermaidDisplayMode.structure)
                    }
                    Text("源码").tag(HCMermaidDisplayMode.source)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 10)

                Divider().overlay(palette.border.opacity(0.6))

                switch mode {
                case .diagram:
                    fullscreenDiagramBody(diagram: activeDiagram, failure: activeFailure, themeSignature: theme.cacheSignature)
                case .structure where hasStructure:
                    fullscreenStructureBody
                case .structure, .source:
                    fullscreenSourceBody
                }
            }
            .navigationTitle(HCMermaidDisplayPolicy.cardTitle(from: request.parsed.title))
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .frame(minHeight: 44)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if let activeDiagram {
                        if HCPhotoLibrarySaver.isSupported {
                            Button {
                                saveDiagramToPhotos(activeDiagram)
                            } label: {
                                Label("保存图片", systemImage: "square.and.arrow.down")
                            }
                            .frame(minHeight: 44)
                            .accessibilityLabel("保存图表图片到相册")
                        }

                        ShareLink(
                            item: HCMermaidPNGTransfer(bitmap: activeDiagram.bitmap, suggestedName: shareFileName),
                            preview: SharePreview(
                                HCMermaidDisplayPolicy.cardTitle(from: request.parsed.title),
                                image: activeDiagram.swiftUIImage
                            )
                        ) {
                            Label("分享图片", systemImage: "square.and.arrow.up")
                        }
                        .frame(minHeight: 44)
                        .accessibilityLabel("分享图表 PNG 图片")
                    }

                    Button {
                        copySource()
                    } label: {
                        Label(copied ? "已复制" : "复制源码", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .frame(minHeight: 44)
                }
            }
        }
        .hcAdaptiveSheetFrame(minWidth: 520, idealWidth: 780, minHeight: 500, idealHeight: 680)
        .task(id: taskKey) {
            if taskKey.retryNonce == 0 {
                if let existing = cached ?? matchingInitial {
                    if renderState?.key != taskKey {
                        renderState = (taskKey, .loaded(existing))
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
                // Sheet dismissed or theme changed.
            } catch let failure as HCMermaidRenderer.Failure {
                guard !Task.isCancelled else { return }
                renderState = (taskKey, .failed(failure))
            } catch {
                guard !Task.isCancelled else { return }
                renderState = (taskKey, .failed(.unavailable))
            }
        }
        .onChange(of: chatUIHost?.loginGeneration) { _, _ in dismiss() }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            copied = false
        }
    }

    @ViewBuilder
    private func fullscreenDiagramBody(
        diagram: HCMermaidRenderedDiagram?,
        failure: HCMermaidRenderer.Failure?,
        themeSignature: String
    ) -> some View {
        if let diagram {
            HCMermaidFullscreenZoomCanvas(diagram: diagram)
                .background(palette.codeBackground)
        } else if let failure {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundStyle(palette.warning)
                Text("图表渲染失败")
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Text(failure.message)
                    .font(.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)

                HStack(spacing: 12) {
                    Button {
                        HCHaptics.selection()
                        retryState = (themeSignature, retryNonce(for: themeSignature) + 1)
                    } label: {
                        Label("重试渲染", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderedProminent)

                    if hasStructure {
                        Button("查看结构") {
                            HCHaptics.selection()
                            mode = .structure
                        }
                        .buttonStyle(.bordered)
                    }

                    Button("查看源码") {
                        HCHaptics.selection()
                        mode = .source
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas)
        } else {
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.regular)
                Text("正在离线渲染图表…")
                    .font(.footnote)
                    .foregroundStyle(palette.textMuted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.codeBackground)
        }
    }

    private var fullscreenStructureBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(request.parsed.edges) { edge in
                    HCMermaidEdgeRow(edge: edge)
                }
                if request.parsed.hasMoreEdges {
                    Label("关系已截断至前 \(HCMermaidParser.maxParsedEdges) 条，可切换「源码」查看完整定义。", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(palette.textMuted)
                        .padding(.top, 4)
                }
            }
            .padding()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.canvas)
    }

    private var fullscreenSourceBody: some View {
        ScrollView([.horizontal, .vertical]) {
            Text(request.source)
                .font(palette.codeFont)
                .foregroundStyle(palette.textPrimary)
                .textSelection(.enabled)
                .padding()
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.codeBackground)
    }

    private func copySource() {
        HCClipboard.copy(request.source)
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
        let saveKey = "mermaid:" + request.id
        let bitmap = diagram.bitmap
        let host = chatUIHost
        Task {
            await HCPhotoLibrarySaver.saveOnce(key: saveKey, toast: { host?.showToast($0) }) {
                let data = await OffMainWork.run(priority: .userInitiated) {
                    HCMermaidPNGCodec.encodePNG(bitmap.cgImage)
                }
                return (data, false)
            }
        }
    }
}
