import CoreGraphics
import Foundation
import HappyClawSession
import WebKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Render Page Protocol (Injectable for Unit Tests)

@MainActor
public protocol HCKaTeXRenderPage: AnyObject {
    var onTermination: (@MainActor () -> Void)? { get set }
    func load(_ complete: @escaping @MainActor (Result<Void, HCKaTeXRenderer.Failure>) -> Void)
    func render(
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool,
        maxWidth: CGFloat,
        completion: @escaping @MainActor (Result<HCKaTeXDrawingMetrics, HCKaTeXRenderer.Failure>) -> Void
    )
    func snapshot(
        metrics: HCKaTeXDrawingMetrics,
        isDisplay: Bool,
        targetScale: CGFloat,
        preservesOriginalColors: Bool,
        completion: @escaping @MainActor (Result<HCKaTeXRenderedFormula, HCKaTeXRenderer.Failure>) -> Void
    )
    func discard()
}

// MARK: - Zero-Network Custom URL Scheme Handler

/// Serves ONLY the exact allowlisted offline KaTeX bundle files under `happyclaw-katex://bundle/`.
/// Every other host, path, traversal attempt, or external scheme is rejected.
public final class HCKaTeXBundleSchemeHandler: NSObject, WKURLSchemeHandler {
    public nonisolated static let scheme = "happyclaw-katex"
    public nonisolated static let host = "bundle"
    public nonisolated static let entryPath = "/katex-render.html"

    public nonisolated static func entryURL() -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.path = entryPath
        return components.url
    }

    /// Resolves an allowlisted bundle asset for `url`, returning `nil` for any foreign host,
    /// traversal segment, query/fragment abuse, or unlisted filename.
    public nonisolated static func resolveResource(
        for url: URL,
        in bundle: Bundle = HCKaTeXResources.resourceBundle
    ) -> (fileURL: URL, mimeType: String)? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == scheme,
              components.host?.lowercased() == host,
              components.port == nil,
              components.user == nil,
              components.password == nil,
              components.query == nil else {
            return nil
        }
        let path = components.path
        guard !path.contains(".."),
              !path.contains("\\"),
              let asset = HCKaTeXResources.allowlistedAssets[path],
              let fileURL = HCKaTeXResources.resourceURL(
                  name: asset.resourceName,
                  ext: asset.fileExtension,
                  in: bundle
              ) else {
            return nil
        }
        let canonical = fileURL.resolvingSymlinksInPath().standardizedFileURL
        guard let bundleRoot = bundle.resourceURL?.resolvingSymlinksInPath().standardizedFileURL,
              canonical.path.hasPrefix(bundleRoot.path + "/") else {
            return nil
        }
        return (canonical, asset.mimeType)
    }

    private let bundle: Bundle
    private let lock = NSLock()
    private var stoppedTaskIDs: Set<ObjectIdentifier> = []

    public init(bundle: Bundle = HCKaTeXResources.resourceBundle) {
        self.bundle = bundle
        super.init()
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        guard let url = urlSchemeTask.request.url,
              let resolved = Self.resolveResource(for: url, in: bundle),
              let data = try? Data(contentsOf: resolved.fileURL) else {
            if !isStopped(taskID) {
                urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
            }
            clearStopped(taskID)
            return
        }
        let headers: [String: String] = [
            "Content-Type": "\(resolved.mimeType); charset=utf-8",
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-store",
        ]
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            if !isStopped(taskID) {
                urlSchemeTask.didFailWithError(URLError(.cannotLoadFromNetwork))
            }
            clearStopped(taskID)
            return
        }
        guard !isStopped(taskID) else {
            clearStopped(taskID)
            return
        }
        urlSchemeTask.didReceive(response)
        guard !isStopped(taskID) else {
            clearStopped(taskID)
            return
        }
        urlSchemeTask.didReceive(data)
        guard !isStopped(taskID) else {
            clearStopped(taskID)
            return
        }
        urlSchemeTask.didFinish()
        clearStopped(taskID)
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        lock.lock()
        stoppedTaskIDs.insert(taskID)
        lock.unlock()
    }

    private func isStopped(_ id: ObjectIdentifier) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stoppedTaskIDs.contains(id)
    }

    private func clearStopped(_ id: ObjectIdentifier) {
        lock.lock()
        stoppedTaskIDs.remove(id)
        lock.unlock()
    }
}

// MARK: - Production Zero-Network WKWebView Page

/// Hidden single-instance `WKWebView` locked strictly to the bundled KaTeX offline page via:
/// 1. Strict CSP (`default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; font-src data:; ...`)
/// 2. `WKURLSchemeHandler` exact-file bundle allowlist (`happyclaw-katex://bundle/...`)
/// 3. `WKContentRuleList` blocking every external URL
/// 4. `WKNavigationDelegate` single-document confinement and `WKUIDelegate` popup denial
@MainActor
public final class WebKitKaTeXRenderPage: NSObject, HCKaTeXRenderPage, WKNavigationDelegate, WKUIDelegate {
    private typealias Failure = HCKaTeXRenderer.Failure

    /// Blocks every external URL while allowing only the custom offline bundle scheme and embedded data-URI fonts.
    public nonisolated static let offlineRuleListJSON =
        #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^happyclaw-katex://bundle/"},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}}]"#

    private static let baselineSize = CGSize(width: 960, height: 480)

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
    public var onTermination: (@MainActor () -> Void)?
    private var onLoad: (@MainActor (Result<Void, Failure>) -> Void)?
    private var loadTask: Task<Void, Never>?
    private var snapshotDelayTask: Task<Void, Never>?
    private var discarded = false
    #if canImport(AppKit)
    private var offscreenWindow: NSWindow?
    #endif

    public init(bundle: Bundle = HCKaTeXResources.resourceBundle) throws {
        self.bundle = bundle
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let schemeHandler = HCKaTeXBundleSchemeHandler(bundle: bundle)
        config.setURLSchemeHandler(schemeHandler, forURLScheme: HCKaTeXBundleSchemeHandler.scheme)

        let initialFrame = CGRect(
            x: -HCKaTeXRenderer.defaultDisplayMaxWidth * 4,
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

    public func load(_ complete: @escaping @MainActor (Result<Void, HCKaTeXRenderer.Failure>) -> Void) {
        guard let entryURL = HCKaTeXBundleSchemeHandler.entryURL(),
              HCKaTeXBundleSchemeHandler.resolveResource(for: entryURL, in: bundle) != nil else {
            complete(.failure(Failure(kind: .unavailable, message: "缺少离线 KaTeX 渲染资源", isRetryable: true)))
            return
        }
        onLoad = complete

        loadTask = Task { @MainActor [weak self] in
            guard let store = WKContentRuleListStore.default() else {
                self?.finishLoading(.failure(.unavailable))
                return
            }
            let identifier = "happyclaw-katex-offline-v1"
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
            self.webView.load(URLRequest(url: entryURL))
        }
    }

    private func finishLoading(_ result: Result<Void, Failure>) {
        let completion = onLoad
        onLoad = nil
        loadTask = nil
        completion?(result)
    }

    // MARK: Navigation Policy & Delegates

    public nonisolated static func isAllowedNavigation(url: URL?, isMainFrame: Bool) -> Bool {
        guard isMainFrame,
              let url,
              let expected = HCKaTeXBundleSchemeHandler.entryURL() else {
            return false
        }
        return url.absoluteString.lowercased() == expected.absoluteString.lowercased()
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = !discarded && Self.isAllowedNavigation(
            url: navigationAction.request.url,
            isMainFrame: navigationAction.targetFrame?.isMainFrame == true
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
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool,
        maxWidth: CGFloat,
        completion: @escaping @MainActor (Result<HCKaTeXDrawingMetrics, HCKaTeXRenderer.Failure>) -> Void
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
        let scaledMaxWidth = max(120, min(maxWidth, HCKaTeXRenderer.defaultDisplayMaxWidth)) * Self.density
        let scaledMaxHeight = min(scaledMaxWidth * 1.5, 2048 * Self.density)
        let colorHex = isDark ? "#F2F2F7" : "#111111"
        let arguments: [String: Any] = [
            "tex": latex,
            "display": isDisplay,
            "points": Double(fontSize * Self.density),
            "colorHex": colorHex,
            "maxWidth": Double(scaledMaxWidth),
            "maxHeight": Double(scaledMaxHeight),
        ]
        webView.callAsyncJavaScript(
            "return await renderKaTeX(tex, display, points, colorHex, maxWidth, maxHeight)",
            arguments: arguments,
            in: nil,
            in: .page
        ) { [weak self] result in
            Task { @MainActor in
                guard let self, !self.discarded else { return }
                let parsed: Result<HCKaTeXDrawingMetrics, Failure>
                switch result {
                case .success(let value):
                    parsed = Self.parseMetrics(from: value, isDisplay: isDisplay, maxWidth: scaledMaxWidth)
                case .failure:
                    parsed = .failure(.unavailable)
                }
                completion(parsed)
            }
        }
    }

    /// Parses `[x, y, width, height]` (display), `[x, y, width, height, baseline, top, bottom]` (inline),
    /// or `{ sourceError: String }` returned by `katex-render.js`.
    /// Rejects oversized geometry with `.sourceError` instead of silently cropping mathematical terms.
    public nonisolated static func parseMetrics(
        from answer: Any?,
        isDisplay: Bool,
        maxWidth: CGFloat = HCKaTeXRenderer.defaultDisplayMaxWidth
    ) -> Result<HCKaTeXDrawingMetrics, HCKaTeXRenderer.Failure> {
        if let dict = answer as? [String: Any], let error = dict["sourceError"] as? String {
            let cleaned = error.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.sourceError(cleaned.isEmpty ? "KaTeX 公式语法解析失败" : cleaned))
        }
        guard let box = answer as? [NSNumber] else {
            return .failure(.unavailable)
        }
        let expectedCount = isDisplay ? 4 : 7
        guard box.count == expectedCount else {
            return .failure(.unavailable)
        }
        let values = box.map(\.doubleValue)
        guard values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else {
            return .failure(.unavailable)
        }
        let capW = max(120, maxWidth)
        let capH = min(capW * 1.5, 2048 * Self.density)
        let maxFrameSide = 4096 * Self.density
        let x = max(0, values[0])
        let y = max(0, values[1])
        let w = values[2]
        let h = values[3]
        guard w <= capW, h <= capH, x + w + 32 <= maxFrameSide, y + h + 32 <= maxFrameSide else {
            return .failure(.sourceError("公式尺寸超过安全渲染上限"))
        }
        let rect = CGRect(x: x, y: y, width: w, height: h)
        let line: HCKaTeXDrawingMetrics.Line? = isDisplay
            ? nil
            : HCKaTeXDrawingMetrics.Line(baseline: values[4], top: values[5], bottom: values[6])
        return .success(HCKaTeXDrawingMetrics(rect: rect, line: line))
    }

    public func snapshot(
        metrics: HCKaTeXDrawingMetrics,
        isDisplay: Bool,
        targetScale: CGFloat,
        preservesOriginalColors: Bool,
        completion: @escaping @MainActor (Result<HCKaTeXRenderedFormula, HCKaTeXRenderer.Failure>) -> Void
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
        let rect = metrics.rect
        let maxFrameSide = 4096 * Self.density
        let neededWidth = rect.maxX + 32
        let neededHeight = rect.maxY + 32
        guard neededWidth <= maxFrameSide, neededHeight <= maxFrameSide else {
            completion(.failure(.sourceError("公式尺寸超过安全渲染上限")))
            return
        }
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
                self.takeSnapshot(
                    metrics: metrics,
                    isDisplay: isDisplay,
                    targetScale: targetScale,
                    preservesOriginalColors: preservesOriginalColors,
                    completion: completion
                )
            }
        } else {
            takeSnapshot(
                metrics: metrics,
                isDisplay: isDisplay,
                targetScale: targetScale,
                preservesOriginalColors: preservesOriginalColors,
                completion: completion
            )
        }
    }

    private func takeSnapshot(
        metrics: HCKaTeXDrawingMetrics,
        isDisplay: Bool,
        targetScale: CGFloat,
        preservesOriginalColors: Bool,
        completion: @escaping @MainActor (Result<HCKaTeXRenderedFormula, Failure>) -> Void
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
        let rect = metrics.rect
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
                guard let raw = Self.extractCGImage(from: image, rect: rect, targetScale: targetScale) else {
                    completion(.failure(.unavailable))
                    return
                }
                if !isDisplay, let line = metrics.line {
                    let cg = raw.cgImage
                    let scale = raw.scale
                    let cropped = await OffMainWork.run(priority: .userInitiated) {
                        HCKaTeXInlineCropper.crop(
                            cg,
                            scale: scale,
                            rect: rect,
                            line: line,
                            preservesOriginalColors: preservesOriginalColors
                        )
                    }
                    guard !self.discarded else { return }
                    if let cropped {
                        completion(.success(cropped))
                        return
                    }
                }
                let logicalSize = CGSize(
                    width: CGFloat(raw.cgImage.width) / raw.scale,
                    height: CGFloat(raw.cgImage.height) / raw.scale
                )
                completion(.success(HCKaTeXRenderedFormula(
                    cgImage: raw.cgImage,
                    logicalSize: logicalSize,
                    scale: raw.scale,
                    baselineFromBottom: 0,
                    preservesOriginalColors: preservesOriginalColors
                )))
            }
        }
    }

    #if canImport(UIKit)
    private static func extractCGImage(
        from image: UIImage,
        rect: CGRect,
        targetScale: CGFloat
    ) -> (cgImage: CGImage, scale: CGFloat)? {
        guard let rawCG = image.cgImage else { return nil }
        let actualScale = image.scale > 0 ? image.scale : max(1, CGFloat(rawCG.width) / max(1, rect.width))
        let desiredScale = targetScale.isFinite && targetScale > 0 ? targetScale : actualScale
        if abs(actualScale - desiredScale) > 0.05,
           let rescaled = rescaleCGImage(
               rawCG,
               pixelWidth: max(1, Int((CGFloat(rawCG.width) * desiredScale / actualScale).rounded())),
               pixelHeight: max(1, Int((CGFloat(rawCG.height) * desiredScale / actualScale).rounded()))
           ) {
            return (rescaled, desiredScale)
        }
        return (rawCG, actualScale)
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
    #elseif canImport(AppKit)
    private static func extractCGImage(
        from image: NSImage,
        rect: CGRect,
        targetScale: CGFloat
    ) -> (cgImage: CGImage, scale: CGFloat)? {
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
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        image.draw(in: NSRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = rep.cgImage else { return nil }
        return (cgImage, Self.density)
    }
    #endif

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
