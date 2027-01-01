import CoreGraphics
import Foundation
import ImageIO
import Testing
import WebKit
@testable import HappyClawChatUI

@Suite("FLP-484 Animated Image Detector, Fullscreen Table & HTML Sandbox Policies")
struct HCAnimatedImageAndTableFullscreenTests {
    // MARK: - Animated Image Detector Helpers

    private static func makeSolidCGImage(width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private static func encodeImage(type: String, frames: Int, width: Int, height: Int) -> Data? {
        guard let frame = makeSolidCGImage(width: width, height: height) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type as CFString, frames, nil) else {
            return nil
        }
        let frameProps: CFDictionary? = type == "com.compuserve.gif"
            ? [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
            : nil
        for _ in 0 ..< frames {
            CGImageDestinationAddImage(dest, frame, frameProps)
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: - Animated Image Detector

    @Test("Detects multi-frame GIF and rejects single-frame, JPEG, invalid, and oversized payloads")
    func animatedImageDetectorBoundaries() throws {
        let animatedGIF = try #require(Self.encodeImage(type: "com.compuserve.gif", frames: 2, width: 16, height: 16))
        #expect(HCAnimatedImageDetector.isAnimated(animatedGIF))

        let staticGIF = try #require(Self.encodeImage(type: "com.compuserve.gif", frames: 1, width: 16, height: 16))
        #expect(!HCAnimatedImageDetector.isAnimated(staticGIF))

        let staticPNG = try #require(Self.encodeImage(type: "public.png", frames: 1, width: 16, height: 16))
        #expect(!HCAnimatedImageDetector.isAnimated(staticPNG))

        let staticJPEG = try #require(Self.encodeImage(type: "public.jpeg", frames: 1, width: 16, height: 16))
        #expect(!HCAnimatedImageDetector.isAnimated(staticJPEG))

        // 4M pixel OOM cap: 2049 x 2049 = 4,198,401 > 4,194,304 -> rejected even when multi-frame
        let oversizedGIF = try #require(Self.encodeImage(type: "com.compuserve.gif", frames: 2, width: 2049, height: 2049))
        #expect(!HCAnimatedImageDetector.isAnimated(oversizedGIF))

        #expect(!HCAnimatedImageDetector.isAnimated(Data()))
        #expect(!HCAnimatedImageDetector.isAnimated(Data("not an image".utf8)))
    }

    // MARK: - Fullscreen Table Policy

    @Test("Distributes spare width evenly for narrow tables and clamps wide columns")
    func fullscreenTableColumnDistribution() {
        // Narrow 2-column table expands evenly to fill 400pt sheet width
        let narrow = HCMarkdownTableFullscreenPolicy.distributedColumnWidths(
            naturalWidths: [100, 120],
            availableWidth: 400
        )
        #expect(narrow == [190, 210])

        // Wide table stays at clamped natural widths (no shrinking below minimum, capped at 360)
        let wide = HCMarkdownTableFullscreenPolicy.distributedColumnWidths(
            naturalWidths: [50, 500, 200],
            availableWidth: 400
        )
        #expect(wide == [88, 360, 200])

        // Empty and non-finite inputs remain safe
        #expect(HCMarkdownTableFullscreenPolicy.distributedColumnWidths(naturalWidths: [], availableWidth: 400).isEmpty)
        let sanitized = HCMarkdownTableFullscreenPolicy.distributedColumnWidths(
            naturalWidths: [.nan, -10],
            availableWidth: .infinity
        )
        #expect(sanitized == [88, 88])
    }

    @Test("Exports fullscreen table cleanly to Markdown and TSV")
    func fullscreenTableMarkdownAndTSVExport() {
        let headers = ["Name", "Notes"]
        let rows = [
            ["Alpha", "a|b\nc"],
            ["Beta", "x<br>y\tz"],
        ]

        let md = HCMarkdownTableFullscreenPolicy.exportMarkdown(headers: headers, rows: rows)
        #expect(md == """
        | Name | Notes |
        | --- | --- |
        | Alpha | a\\|b<br>c |
        | Beta | x<br>y\tz |
        """)

        let alignedMD = HCMarkdownTableFullscreenPolicy.exportMarkdown(
            headers: headers,
            rows: rows,
            alignments: [.leading, .trailing]
        )
        #expect(alignedMD.contains("| --- | ---: |"))

        let tsv = HCMarkdownTableFullscreenPolicy.exportTSV(headers: headers, rows: rows)
        #expect(tsv == "Name\tNotes\nAlpha\ta|b c\nBeta\tx y z")

        let csv = HCMarkdownTableFullscreenPolicy.exportCSV(
            headers: ["Name", "Quote, Note"],
            rows: [["Alpha", #"He said "hi", ok"#], ["Beta", "line1<br>line2"]]
        )
        #expect(csv == "Name,\"Quote, Note\"\nAlpha,\"He said \"\"hi\"\", ok\"\nBeta,\"line1\nline2\"")

        #expect(HCMarkdownTableFullscreenPolicy.plainCellCopyText("**Bold** `code`") == "Bold code")
        #expect(HCMarkdownTableFullscreenPolicy.summaryLabel(headers: headers, rows: rows) == "2 行 · 2 列")
    }

    @Test("Fullscreen table natural width cache avoids re-measuring rows when toolbar state changes")
    @MainActor
    func fullscreenTableNaturalWidthCacheIsReused() {
        let cache = HCFullscreenTableWidthCache()
        let key = HCFullscreenTableWidthCache.Key(
            headers: ["Col A", "Col B"],
            rows: [["1", "2"]],
            dynamicTypeSize: .large
        )
        let first = cache.widths(for: key) { [100, 140] }
        let second = cache.widths(for: key) { [999, 999] }
        #expect(first == [100, 140])
        #expect(second == [100, 140])
        #expect(cache.measurementCount == 1)

        let largerKey = HCFullscreenTableWidthCache.Key(
            headers: ["Col A", "Col B"],
            rows: [["1", "2"]],
            dynamicTypeSize: .xxLarge
        )
        let third = cache.widths(for: largerKey) { [130, 180] }
        #expect(third == [130, 180])
        #expect(cache.measurementCount == 2)
    }

    // MARK: - HTML/SVG Sandbox Preview Policy

    @Test("Detects complete HTML/SVG documents and enforces strict about:blank navigation sandbox")
    func htmlSandboxDetectionAndNavigationLock() throws {
        #expect(HCHTMLSandboxPreviewPolicy.isPreviewable(language: "html", code: "<!DOCTYPE html><html><body>Hi</body></html>"))
        #expect(HCHTMLSandboxPreviewPolicy.isPreviewable(language: "HTML", code: "<body><p>Hi</p></body>"))
        #expect(HCHTMLSandboxPreviewPolicy.isPreviewable(language: "svg", code: "<svg width=\"100\" height=\"100\"></svg>"))

        // Partial fragments and non-HTML languages must NOT expose preview button
        #expect(!HCHTMLSandboxPreviewPolicy.isPreviewable(language: "html", code: "<div>just a snippet</div>"))
        #expect(!HCHTMLSandboxPreviewPolicy.isPreviewable(language: "swift", code: "<html><body>string</body></html>"))
        #expect(!HCHTMLSandboxPreviewPolicy.isPreviewable(language: "html", code: "   "))

        // Navigation allowlist permits ONLY main-frame about:blank
        let aboutBlank = try #require(URL(string: "about:blank"))
        let httpsURL = try #require(URL(string: "https://example.com"))
        let httpURL = try #require(URL(string: "http://example.com"))
        let fileURL = try #require(URL(string: "file:///etc/passwd"))
        let jsURL = try #require(URL(string: "javascript:alert(1)"))

        #expect(HCHTMLSandboxPreviewPolicy.allowsNavigation(url: aboutBlank, isMainFrame: true))
        #expect(!HCHTMLSandboxPreviewPolicy.allowsNavigation(url: aboutBlank, isMainFrame: false))
        #expect(!HCHTMLSandboxPreviewPolicy.allowsNavigation(url: httpsURL, isMainFrame: true))
        #expect(!HCHTMLSandboxPreviewPolicy.allowsNavigation(url: httpURL, isMainFrame: true))
        #expect(!HCHTMLSandboxPreviewPolicy.allowsNavigation(url: fileURL, isMainFrame: true))
        #expect(!HCHTMLSandboxPreviewPolicy.allowsNavigation(url: jsURL, isMainFrame: true))
        #expect(!HCHTMLSandboxPreviewPolicy.allowsNavigation(url: nil, isMainFrame: true))

        // Wrapped document always injects strict zero-network CSP
        let wrappedSVG = HCHTMLSandboxPreviewPolicy.wrappedDocumentHTML(
            language: "svg",
            code: "<svg></svg>",
            isDark: true
        )
        #expect(wrappedSVG.contains("Content-Security-Policy"))
        #expect(wrappedSVG.contains("default-src 'none'"))
        #expect(wrappedSVG.contains("<svg></svg>"))
    }

    @Test("Sandbox coordinator fails closed when WKContentRuleList cannot be installed and never loads HTML")
    @MainActor
    func htmlSandboxFailsClosedWithoutRuleList() async {
        let coordinator = HCHTMLSandboxCoordinator()
        var observedStates: [HCHTMLSandboxLoadState] = []
        coordinator.onStateChange = { observedStates.append($0) }
        coordinator.ruleListProvider = { nil }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)

        coordinator.configureAndLoad("<html><body>Secret</body></html>", in: webView)
        await coordinator.waitForPendingLoad()

        #expect(!coordinator.ruleListApplied)
        #expect(coordinator.loadedHTMLCount == 0)
        #expect(coordinator.state == .failed)
        #expect(observedStates.last == .failed)

        // Subsequent updates must also stay fail-closed and never skip rule-list installation.
        coordinator.configureAndLoad("<html><body>Second</body></html>", in: webView)
        await coordinator.waitForPendingLoad()

        #expect(!coordinator.ruleListApplied)
        #expect(coordinator.loadedHTMLCount == 0)
        #expect(coordinator.state == .failed)
    }
}
