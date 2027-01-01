import SwiftUI
import WebKit
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Sandbox Policy & Document Detection

/// Pure detection, CSP wrapping, and strict navigation allowlist policy for offline HTML/SVG
/// code-block previews (zero external network access, zero external navigation).
public enum HCHTMLSandboxPreviewPolicy {
    /// Content-Security-Policy blocking every external origin, frame, form submission, and object.
    public static let sandboxCSPMetaTag =
        #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data: blob:; font-src data:; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none';">"#

    /// Blocks every network/file subresource at the WebKit content-rule layer as defense in depth.
    public static let blockAllRequestsRuleListJSON =
        #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#

    public static func canonicalLanguage(_ language: String) -> String {
        language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .first?
            .lowercased() ?? ""
    }

    /// Fast O(1) language check so non-HTML/SVG code blocks never inspect or assemble their code.
    public static func isPreviewableLanguage(_ language: String) -> Bool {
        let lang = canonicalLanguage(language)
        return lang == "html" || lang == "svg"
    }

    /// True only when language is `html` or `svg` AND content contains a complete HTML/SVG root
    /// marker (`<html`, `<!doctype`, `<svg`, or `<body`). Scans without copying or lowercasing the entire string.
    public static func isPreviewable(language: String, code: String) -> Bool {
        guard isPreviewableLanguage(language), code.utf8.contains(UInt8(ascii: "<")) else { return false }
        return code.range(of: "<html", options: .caseInsensitive) != nil
            || code.range(of: "<!doctype", options: .caseInsensitive) != nil
            || code.range(of: "<svg", options: .caseInsensitive) != nil
            || code.range(of: "<body", options: .caseInsensitive) != nil
    }

    /// Strict navigation allowlist: only `about:blank` in the main frame may load.
    /// Rejects `http:`, `https:`, `file:`, `data:`, `javascript:`, `mailto:`, `tel:`, and all subframes.
    public static func allowsNavigation(url: URL?, isMainFrame: Bool) -> Bool {
        guard isMainFrame, let url else { return false }
        return url.absoluteString.lowercased() == "about:blank"
    }

    /// Wraps raw HTML or standalone SVG with a strict zero-network CSP meta header.
    public static func wrappedDocumentHTML(language: String, code: String, isDark: Bool) -> String {
        let lang = canonicalLanguage(language)
        let lower = code.lowercased()
        let bg = isDark ? "#121214" : "#ffffff"
        let fg = isDark ? "#f2f2f5" : "#18181b"

        if lang == "svg", !lower.contains("<html"), !lower.contains("<!doctype") {
            return """
            <!doctype html>
            <html>
            <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0">
            \(sandboxCSPMetaTag)
            <style>
            html, body { margin: 0; padding: 16px; background: \(bg); color: \(fg); min-height: 100vh; box-sizing: border-box; display: flex; align-items: center; justify-content: center; }
            svg { max-width: 100%; height: auto; }
            </style>
            </head>
            <body>
            \(code)
            </body>
            </html>
            """
        }

        if let headRange = code.range(of: "<head", options: [.caseInsensitive]),
           let headClose = code.range(of: ">", range: headRange.upperBound ..< code.endIndex) {
            var injected = code
            injected.insert(contentsOf: "\n\(sandboxCSPMetaTag)\n", at: headClose.upperBound)
            return injected
        }

        if lower.contains("<html") || lower.contains("<!doctype") {
            return "\(sandboxCSPMetaTag)\n\(code)"
        }

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        \(sandboxCSPMetaTag)
        </head>
        \(code)
        </html>
        """
    }
}

public enum HCHTMLSandboxLoadState: Sendable, Equatable {
    case preparing
    case ready
    case failed
}

// MARK: - Sandboxed Preview Sheet

/// Offline sandbox preview sheet for complete HTML / SVG code blocks.
public struct HCHTMLSandboxPreviewSheet: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    public let language: String
    public let code: String

    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var loadState: HCHTMLSandboxLoadState = .preparing
    @State private var reloadGeneration: Int = 0

    public init(language: String, code: String) {
        self.language = language
        self.code = code
    }

    private var sheetTitle: String {
        HCHTMLSandboxPreviewPolicy.canonicalLanguage(language) == "svg" ? "SVG 预览" : "HTML 预览"
    }

    public var body: some View {
        let document = HCHTMLSandboxPreviewPolicy.wrappedDocumentHTML(
            language: language,
            code: code,
            isDark: palette.isDark
        )
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: loadState == .failed ? "exclamationmark.shield" : "lock.shield")
                        .hcFont(.micro, weight: .semibold)
                    Text(
                        loadState == .failed
                            ? "离线沙箱初始化失败 · 已阻止网页加载，仅展示源码"
                            : "离线沙箱预览 · 已拦截外部网络与跳转"
                    )
                    .hcFont(.micro)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(loadState == .failed ? palette.warning : palette.textMuted)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(palette.surface.opacity(0.75))

                Divider().overlay(palette.border.opacity(0.6))

                if loadState == .failed {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Text("无法安装 WebKit 断网拦截规则，已按安全策略中止渲染。")
                                .hcFont(.meta)
                                .foregroundStyle(palette.textSecondary)
                            Spacer(minLength: 0)
                            Button("重试") {
                                loadState = .preparing
                                reloadGeneration &+= 1
                            }
                            .buttonStyle(.borderless)
                            .tint(palette.accent)
                        }
                        ScrollView([.vertical, .horizontal]) {
                            Text(code)
                                .font(palette.codeFont)
                                .foregroundStyle(palette.textPrimary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(palette.codeBackground)
                        )
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(palette.canvas)
                } else {
                    HCHTMLSandboxWebView(
                        html: document,
                        reloadGeneration: reloadGeneration,
                        onStateChange: { newState in
                            if loadState != newState { loadState = newState }
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(sheetTitle)
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose(doneOnMac: true) { dismiss() }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        HCClipboard.copy(code)
                        HCHaptics.success()
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            copied = true
                        }
                        copyResetTask?.cancel()
                        copyResetTask = Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            guard !Task.isCancelled else { return }
                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                copied = false
                            }
                        }
                    } label: {
                        Label(copied ? "已复制" : "复制源码", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityLabel("复制源码")
                }
            }
        }
        .presentationDetents([.large])
        .hcAdaptiveSheetFrame(minWidth: 520, idealWidth: 800, minHeight: 500, idealHeight: 680)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            copied = false
        }
    }
}

// MARK: - Sandboxed WKWebView Coordinator

@MainActor
final class HCHTMLSandboxCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    var lastLoadedHTML: String?
    var lastReloadGeneration: Int = 0
    private(set) var ruleListApplied = false
    private(set) var state: HCHTMLSandboxLoadState = .preparing
    private(set) var loadedHTMLCount = 0
    private var loadTask: Task<Void, Never>?
    var onStateChange: (@MainActor (HCHTMLSandboxLoadState) -> Void)?
    /// Injectable rule-list resolver for deterministic unit testing of fail-closed behavior.
    var ruleListProvider: @MainActor () async -> WKContentRuleList? = {
        guard let store = WKContentRuleListStore.default() else { return nil }
        let identifier = "io.happyclaw.htmlSandbox.blockAll.v1"
        if let existing = try? await store.contentRuleList(forIdentifier: identifier) {
            return existing
        }
        return try? await store.compileContentRuleList(
            forIdentifier: identifier,
            encodedContentRuleList: HCHTMLSandboxPreviewPolicy.blockAllRequestsRuleListJSON
        )
    }

    func cancelPendingLoad() {
        loadTask?.cancel()
        loadTask = nil
    }

    private func setState(_ next: HCHTMLSandboxLoadState) {
        state = next
        onStateChange?(next)
    }

    func configureAndLoad(_ html: String, reloadGeneration: Int = 0, in webView: WKWebView) {
        if lastLoadedHTML == html, lastReloadGeneration == reloadGeneration, ruleListApplied {
            return
        }
        lastLoadedHTML = html
        lastReloadGeneration = reloadGeneration
        if ruleListApplied {
            setState(.ready)
            loadedHTMLCount += 1
            webView.loadHTMLString(html, baseURL: nil)
            return
        }
        loadTask?.cancel()
        setState(.preparing)
        loadTask = Task { @MainActor [weak self, weak webView] in
            guard let self else { return }
            let rules = await self.ruleListProvider()
            guard !Task.isCancelled, let webView else { return }
            guard let rules else {
                // Fail closed: never load HTML when the network-blocking rule list is unavailable.
                self.ruleListApplied = false
                webView.stopLoading()
                self.setState(.failed)
                return
            }
            webView.configuration.userContentController.add(rules)
            self.ruleListApplied = true
            self.setState(.ready)
            if self.lastLoadedHTML == html, self.lastReloadGeneration == reloadGeneration {
                self.loadedHTMLCount += 1
                webView.loadHTMLString(html, baseURL: nil)
            }
        }
    }

    /// Awaits any in-flight rule-list installation task (used by unit tests).
    func waitForPendingLoad() async {
        await loadTask?.value
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? false
        let allowed = navigationAction.navigationType == .other
            && HCHTMLSandboxPreviewPolicy.allowsNavigation(url: navigationAction.request.url, isMainFrame: isMainFrame)
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        let allowed = HCHTMLSandboxPreviewPolicy.allowsNavigation(
            url: navigationResponse.response.url,
            isMainFrame: navigationResponse.isForMainFrame
        )
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }
}

@MainActor
private func makeSandboxedWebView(coordinator: HCHTMLSandboxCoordinator) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.defaultWebpagePreferences.allowsContentJavaScript = true
    let webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = coordinator
    webView.uiDelegate = coordinator
    webView.allowsLinkPreview = false
    webView.allowsBackForwardNavigationGestures = false
    return webView
}

#if canImport(UIKit)
private struct HCHTMLSandboxWebView: UIViewRepresentable {
    let html: String
    let reloadGeneration: Int
    let onStateChange: @MainActor (HCHTMLSandboxLoadState) -> Void

    func makeCoordinator() -> HCHTMLSandboxCoordinator { HCHTMLSandboxCoordinator() }

    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.onStateChange = onStateChange
        let webView = makeSandboxedWebView(coordinator: context.coordinator)
        context.coordinator.configureAndLoad(html, reloadGeneration: reloadGeneration, in: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onStateChange = onStateChange
        context.coordinator.configureAndLoad(html, reloadGeneration: reloadGeneration, in: webView)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: HCHTMLSandboxCoordinator) {
        coordinator.cancelPendingLoad()
        webView.stopLoading()
    }
}
#elseif canImport(AppKit)
private struct HCHTMLSandboxWebView: NSViewRepresentable {
    let html: String
    let reloadGeneration: Int
    let onStateChange: @MainActor (HCHTMLSandboxLoadState) -> Void

    func makeCoordinator() -> HCHTMLSandboxCoordinator { HCHTMLSandboxCoordinator() }

    func makeNSView(context: Context) -> WKWebView {
        context.coordinator.onStateChange = onStateChange
        let webView = makeSandboxedWebView(coordinator: context.coordinator)
        context.coordinator.configureAndLoad(html, reloadGeneration: reloadGeneration, in: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onStateChange = onStateChange
        context.coordinator.configureAndLoad(html, reloadGeneration: reloadGeneration, in: webView)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: HCHTMLSandboxCoordinator) {
        coordinator.cancelPendingLoad()
        webView.stopLoading()
    }
}
#endif
