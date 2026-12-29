import CoreGraphics
import Foundation
import WebKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Bundle Resources

public enum HCMermaidResources {
    public static var resourceBundle: Bundle { .module }

    public static func renderHTMLURL(in bundle: Bundle = HCMermaidResources.resourceBundle) -> URL? {
        if let url = bundle.url(forResource: "mermaid-render", withExtension: "html", subdirectory: "Mermaid") {
            return url
        }
        return bundle.url(forResource: "mermaid-render", withExtension: "html")
    }

    public static func mermaidScriptURL(in bundle: Bundle = HCMermaidResources.resourceBundle) -> URL? {
        if let url = bundle.url(forResource: "mermaid.min", withExtension: "js", subdirectory: "Mermaid") {
            return url
        }
        return bundle.url(forResource: "mermaid.min", withExtension: "js")
    }

    public static func licenseURL(in bundle: Bundle = HCMermaidResources.resourceBundle) -> URL? {
        if let url = bundle.url(forResource: "mermaid-LICENSE", withExtension: "txt", subdirectory: "Mermaid") {
            return url
        }
        return bundle.url(forResource: "mermaid-LICENSE", withExtension: "txt")
    }
}

// MARK: - Production Zero-Network WKWebView Page

/// Hidden single-instance `WKWebView` locked to the bundled `mermaid-render.html` via CSP,
/// `WKContentRuleList`, symlink-canonicalized single-document `WKNavigationDelegate` confinement,
/// and `WKUIDelegate` popup denial.
@MainActor
public final class WebKitMermaidRenderPage: NSObject, HCMermaidRenderPage, WKNavigationDelegate, WKUIDelegate {
    private typealias Failure = HCMermaidRenderer.Failure

    /// Blocks every request except `file:` URLs inside the local Mermaid resource bundle.
    private static let offlineRuleListJSON = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^file:"},"action":{"type":"ignore-previous-rules"}}]"#

    private static let baselineSize = CGSize(width: 960, height: 640)

    /// macOS offscreen windows paint at 1× unless we scale CSS points by 2× for Retina sharpness.
    public nonisolated static var density: CGFloat {
        #if canImport(UIKit)
        1.0
        #else
        2.0
        #endif
    }

    public let webView: WKWebView
    private let bundle: Bundle
    private var allowedHTMLURL: URL?
    public var onTermination: (@MainActor () -> Void)?
    private var onLoad: (@MainActor (Result<Void, Failure>) -> Void)?
    private var loadTask: Task<Void, Never>?
    private var snapshotDelayTask: Task<Void, Never>?
    private var discarded = false
    #if canImport(AppKit)
    private var offscreenWindow: NSWindow?
    #endif

    public init(bundle: Bundle = HCMermaidResources.resourceBundle) throws {
        self.bundle = bundle
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let initialFrame = CGRect(
            x: -HCMermaidRenderer.defaultMaxWidth * 4,
            y: 0,
            width: Self.baselineSize.width,
            height: Self.baselineSize.height
        )
        webView = WKWebView(frame: initialFrame, configuration: config)
        super.init()

        #if canImport(UIKit)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.contentInset = .zero
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true

        guard ensureAttachedToWindow() else {
            throw Failure.unavailable
        }
        #elseif canImport(AppKit)
        webView.setValue(false, forKey: "drawsBackground")
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: Self.baselineSize.width, height: Self.baselineSize.height),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.ignoresCycle, .stationary, .transient]
        window.contentView = webView
        window.orderBack(nil)
        offscreenWindow = window
        #endif

        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    public func load(_ complete: @escaping @MainActor (Result<Void, HCMermaidRenderer.Failure>) -> Void) {
        guard let htmlURL = HCMermaidResources.renderHTMLURL(in: bundle) else {
            complete(.failure(Failure(kind: .unavailable, message: "缺少离线 Mermaid 渲染资源", isRetryable: true)))
            return
        }
        let canonicalHTML = htmlURL.resolvingSymlinksInPath().standardizedFileURL
        let directoryURL = canonicalHTML.deletingLastPathComponent()
        allowedHTMLURL = canonicalHTML
        onLoad = complete

        loadTask = Task { @MainActor [weak self] in
            guard let store = WKContentRuleListStore.default() else {
                self?.finishLoading(.failure(.unavailable))
                return
            }
            let identifier = "happyclaw-mermaid-offline-v1"
            let existing = try? await store.contentRuleList(forIdentifier: identifier)
            let rules: WKContentRuleList?
            if let existing {
                rules = existing
            } else {
                rules = try? await store.compileContentRuleList(
                    forIdentifier: identifier,
                    encodedContentRuleList: Self.offlineRuleListJSON
                )
            }
            guard let self, !self.discarded else { return }
            guard let rules else {
                self.finishLoading(.failure(.unavailable))
                return
            }
            self.webView.configuration.userContentController.add(rules)
            self.webView.loadFileURL(canonicalHTML, allowingReadAccessTo: directoryURL)
        }
    }

    private func finishLoading(_ result: Result<Void, Failure>) {
        let completion = onLoad
        onLoad = nil
        loadTask = nil
        completion?(result)
    }

    // MARK: Navigation Policy & Delegates

    public nonisolated static func isAllowedNavigation(
        url: URL?,
        isMainFrame: Bool,
        allowedHTMLURL: URL?
    ) -> Bool {
        guard isMainFrame,
              let url,
              url.isFileURL,
              let allowedHTMLURL else {
            return false
        }
        return url.resolvingSymlinksInPath().standardizedFileURL
            == allowedHTMLURL.resolvingSymlinksInPath().standardizedFileURL
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = !discarded && Self.isAllowedNavigation(
            url: navigationAction.request.url,
            isMainFrame: navigationAction.targetFrame?.isMainFrame == true,
            allowedHTMLURL: allowedHTMLURL
        )
        decisionHandler(allowed ? .allow : .cancel)
    }

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoading(.success(()))
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading(.failure(.unavailable))
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(.failure(.unavailable))
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onTermination?()
    }

    // MARK: Render & Snapshot

    public func render(
        source: String,
        theme: HCMermaidTheme,
        maxWidth: CGFloat,
        fontSize: CGFloat,
        completion: @escaping @MainActor (Result<CGRect, HCMermaidRenderer.Failure>) -> Void
    ) {
        #if canImport(UIKit)
        guard !discarded, ensureAttachedToWindow() else {
            completion(.failure(.unavailable))
            return
        }
        #else
        guard !discarded, webView.window != nil else {
            completion(.failure(.unavailable))
            return
        }
        #endif
        let scaledMaxWidth = max(120, min(maxWidth, HCMermaidRenderer.defaultMaxWidth)) * Self.density
        let scaledMaxHeight = min(scaledMaxWidth * 1.5, 3072 * Self.density)
        // Bound total decoded snapshot bitmap to <= ~9M physical pixels (~36 MB RGBA, under 40 MB cache cap).
        let backingScale: CGFloat
        #if canImport(UIKit)
        backingScale = max(1.0, webView.traitCollection.displayScale)
        #else
        backingScale = 1.0 // `scaledMaxWidth` already accounts for 2x CSS density on macOS
        #endif
        let maxAreaCSS = 9_000_000.0 / Double(backingScale * backingScale)
        let arguments: [String: Any] = [
            "source": source,
            "themeConfig": theme.jsConfig(fontSize: fontSize * Self.density),
            "maxWidth": Double(scaledMaxWidth),
            "maxHeight": Double(scaledMaxHeight),
            "maxArea": maxAreaCSS,
        ]
        webView.callAsyncJavaScript(
            "return await renderMermaid(source, themeConfig, maxWidth, maxHeight, maxArea)",
            arguments: arguments,
            in: nil,
            in: .page
        ) { [weak self] result in
            Task { @MainActor in
                guard let self, !self.discarded else { return }
                let parsed: Result<CGRect, Failure>
                switch result {
                case .success(let value):
                    parsed = Self.bounds(from: value, maxWidth: scaledMaxWidth)
                case .failure:
                    parsed = .failure(.unavailable)
                }
                completion(parsed)
            }
        }
    }

    /// Parses `[x, y, width, height]` or `{ sourceError: String }` returned by `mermaid-render.js`.
    public nonisolated static func bounds(
        from answer: Any?,
        maxWidth: CGFloat = HCMermaidRenderer.defaultMaxWidth
    ) -> Result<CGRect, HCMermaidRenderer.Failure> {
        if let dict = answer as? [String: Any], let error = dict["sourceError"] as? String {
            let cleaned = error.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.sourceError(cleaned.isEmpty ? "Mermaid 语法解析失败" : cleaned))
        }
        guard let box = answer as? [NSNumber], box.count == 4 else {
            return .failure(.unavailable)
        }
        let values = box.map(\.doubleValue)
        guard values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else {
            return .failure(.unavailable)
        }
        let capW = max(256, maxWidth + 128)
        let capH = min(capW * 2, 3200 * Self.density)
        let capOrigin = capW
        let rect = CGRect(
            x: min(max(0, values[0]), capOrigin),
            y: min(max(0, values[1]), capOrigin),
            width: min(values[2], capW),
            height: min(values[3], capH)
        )
        return .success(rect)
    }

    public func snapshot(
        rect: CGRect,
        targetScale: CGFloat,
        completion: @escaping @MainActor (Result<HCMermaidRenderedDiagram, HCMermaidRenderer.Failure>) -> Void
    ) {
        #if canImport(UIKit)
        guard !discarded, ensureAttachedToWindow() else {
            completion(.failure(.unavailable))
            return
        }
        #else
        guard !discarded, webView.window != nil else {
            completion(.failure(.unavailable))
            return
        }
        #endif
        let maxFrameSide = 4096 * Self.density
        let neededWidth = min(maxFrameSide, rect.maxX + 32)
        let neededHeight = min(maxFrameSide, rect.maxY + 32)
        if webView.frame.width < neededWidth || webView.frame.height < neededHeight {
            let nextSize = CGSize(
                width: max(webView.frame.width, neededWidth),
                height: max(webView.frame.height, neededHeight)
            )
            webView.frame.size = nextSize
            #if canImport(AppKit)
            offscreenWindow?.setContentSize(nextSize)
            #endif
            snapshotDelayTask?.cancel()
            snapshotDelayTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !self.discarded, !Task.isCancelled else { return }
                self.takeSnapshot(rect: rect, targetScale: targetScale, completion: completion)
            }
        } else {
            takeSnapshot(rect: rect, targetScale: targetScale, completion: completion)
        }
    }

    private func takeSnapshot(
        rect: CGRect,
        targetScale: CGFloat,
        completion: @escaping @MainActor (Result<HCMermaidRenderedDiagram, Failure>) -> Void
    ) {
        #if canImport(UIKit)
        guard !discarded, ensureAttachedToWindow() else {
            completion(.failure(.unavailable))
            return
        }
        #else
        guard !discarded, webView.window != nil else {
            completion(.failure(.unavailable))
            return
        }
        #endif
        let config = WKSnapshotConfiguration()
        config.rect = rect
        #if canImport(UIKit)
        config.afterScreenUpdates = true
        #else
        config.afterScreenUpdates = false
        #endif

        webView.takeSnapshot(with: config) { [weak self] image, _ in
            Task { @MainActor in
                guard let self, !self.discarded else { return }
                self.restoreBaselineFrameIfOversized()
                guard let image else {
                    completion(.failure(.unavailable))
                    return
                }
                // Note: `renderMermaid` clears `#out` synchronously before each draw, so we
                // intentionally avoid fire-and-forget post-snapshot JS cleanup that could race
                // the next queued job on the shared WKWebView.
                #if canImport(UIKit)
                guard let rawCG = image.cgImage else {
                    completion(.failure(.unavailable))
                    return
                }
                let actualScale = image.scale > 0 ? image.scale : max(1, CGFloat(rawCG.width) / max(1, rect.width))
                let desiredScale = targetScale.isFinite && targetScale > 0 ? targetScale : actualScale
                let finalCG: CGImage
                let finalScale: CGFloat
                if abs(actualScale - desiredScale) > 0.05,
                   let rescaled = Self.rescaleCGImage(
                       rawCG,
                       pixelWidth: max(1, Int((CGFloat(rawCG.width) * desiredScale / actualScale).rounded())),
                       pixelHeight: max(1, Int((CGFloat(rawCG.height) * desiredScale / actualScale).rounded()))
                   ) {
                    finalCG = rescaled
                    finalScale = desiredScale
                } else {
                    finalCG = rawCG
                    finalScale = actualScale
                }
                let logicalSize = CGSize(
                    width: CGFloat(finalCG.width) / finalScale,
                    height: CGFloat(finalCG.height) / finalScale
                )
                completion(.success(HCMermaidRenderedDiagram(cgImage: finalCG, logicalSize: logicalSize, scale: finalScale)))
                #elseif canImport(AppKit)
                let pixelWidth = max(1, Int(rect.width.rounded(.up)))
                let pixelHeight = max(1, Int(rect.height.rounded(.up)))
                guard let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: pixelWidth,
                    pixelsHigh: pixelHeight,
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                ), let graphicsContext = NSGraphicsContext(bitmapImageRep: rep) else {
                    completion(.failure(.unavailable))
                    return
                }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = graphicsContext
                image.draw(in: NSRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
                NSGraphicsContext.restoreGraphicsState()
                guard let cgImage = rep.cgImage else {
                    completion(.failure(.unavailable))
                    return
                }
                let scale = Self.density
                let logicalSize = CGSize(
                    width: CGFloat(cgImage.width) / scale,
                    height: CGFloat(cgImage.height) / scale
                )
                completion(.success(HCMermaidRenderedDiagram(cgImage: cgImage, logicalSize: logicalSize, scale: scale)))
                #endif
            }
        }
    }

    private func restoreBaselineFrameIfOversized() {
        guard webView.frame.width > Self.baselineSize.width || webView.frame.height > Self.baselineSize.height else {
            return
        }
        webView.frame.size = Self.baselineSize
        #if canImport(AppKit)
        offscreenWindow?.setContentSize(Self.baselineSize)
        #endif
    }

    #if canImport(UIKit)
    /// Re-attaches the offscreen `WKWebView` to a surviving foreground window when its prior host
    /// window is closed in a multi-window iPadOS / Stage Manager session (`webView.window == nil`).
    @discardableResult
    public func ensureAttachedToWindow(preferredWindow: UIWindow? = nil) -> Bool {
        guard !discarded else { return false }
        if let currentWindow = webView.window, currentWindow.windowScene != nil {
            return true
        }
        guard let targetWindow = preferredWindow ?? Self.findHostWindow() else {
            return false
        }
        if webView.superview !== targetWindow {
            webView.removeFromSuperview()
            targetWindow.insertSubview(webView, at: 0)
        }
        return webView.window != nil
    }

    private static func findHostWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let preferredScene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        let normalWindows: (UIWindowScene) -> [UIWindow] = { scene in
            scene.windows.filter { !$0.isHidden && $0.windowLevel == .normal }
        }
        return preferredScene.flatMap { normalWindows($0).first(where: \.isKeyWindow) ?? normalWindows($0).first }
            ?? scenes.flatMap(normalWindows).first
            ?? preferredScene?.windows.first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
    }

    private static func rescaleCGImage(_ source: CGImage, pixelWidth: Int, pixelHeight: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        return ctx.makeImage()
    }
    #endif

    public func discard() {
        discarded = true
        onLoad = nil
        onTermination = nil
        loadTask?.cancel()
        loadTask = nil
        snapshotDelayTask?.cancel()
        snapshotDelayTask = nil
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        webView.removeFromSuperview()
        #if canImport(AppKit)
        offscreenWindow?.contentView = nil
        offscreenWindow?.close()
        offscreenWindow = nil
        #endif
    }
}
