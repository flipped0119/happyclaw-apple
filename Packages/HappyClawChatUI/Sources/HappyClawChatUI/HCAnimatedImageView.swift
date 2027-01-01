import Foundation
import ImageIO
import SwiftUI
import HappyClawFeatureSupport
import HappyClawSession
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Animated Image Detection (GIF / WebP / APNG, 4M Pixel Cap)

/// Detects animated GIF, WebP, and APNG payloads via ImageIO headers without decoding pixels.
public enum HCAnimatedImageDetector {
    /// Maximum pixels per frame (4M = ~16 MB RGBA) decoded repeatedly on demand to prevent OOM.
    public nonisolated static let maximumFramePixels = MarkdownImageStore.maximumAnimatedFramePixels

    /// Uniform type identifiers that can carry timed animation frames (excluding multi-page TIFF/ICO/HEIC depth).
    public nonisolated static let supportedTypeIdentifiers: Set<String> = MarkdownImageStore.supportedAnimatedTypeIdentifiers

    /// True when `data` is a multi-frame GIF, animated WebP, or APNG within the 4M-pixel frame budget.
    public nonisolated static func isAnimated(_ data: Data) -> Bool {
        MarkdownImageStore.detectAnimatedImage(data)
    }
}

// MARK: - Playing Image View (On-Demand Frame Decoding, Window-Bound, Accessibility-Respecting)

/// Renders a decoded `ChatBitmap`, playing frame-by-frame on demand when `animatedData` is a
/// supported animated GIF/WebP/APNG and `@Environment(\.accessibilityPlayAnimatedImages)` is enabled.
/// Falls back to the static first frame otherwise.
///
/// Never calls `CGImageSourceCreateWithData` synchronously in `body`: callers pass a precomputed
/// `isAnimated` flag from off-main decoding; if omitted, detection runs once off the main actor.
public struct HCPlayingImageView: View {
    public let bitmap: ChatBitmap
    public let animatedData: Data?
    public let isAnimated: Bool?
    public var contentMode: ContentMode = .fit
    @Environment(\.accessibilityPlayAnimatedImages) private var playAnimatedImages
    @State private var detectedAnimated: Bool?

    public init(
        bitmap: ChatBitmap,
        animatedData: Data?,
        isAnimated: Bool? = nil,
        contentMode: ContentMode = .fit
    ) {
        self.bitmap = bitmap
        self.animatedData = animatedData
        self.isAnimated = isAnimated
        self.contentMode = contentMode
    }

    private var resolvedIsAnimated: Bool {
        if let isAnimated { return isAnimated }
        return detectedAnimated ?? false
    }

    private struct FallbackDetectionKey: Equatable {
        let disabled: Bool
        let count: Int
        let head: Data
        let tail: Data
        let bitmapID: ObjectIdentifier
    }

    private var fallbackDetectionKey: FallbackDetectionKey {
        guard isAnimated == nil, let animatedData else {
            return FallbackDetectionKey(
                disabled: true,
                count: 0,
                head: Data(),
                tail: Data(),
                bitmapID: ObjectIdentifier(bitmap.cgImage)
            )
        }
        return FallbackDetectionKey(
            disabled: false,
            count: animatedData.count,
            head: Data(animatedData.prefix(32)),
            tail: Data(animatedData.suffix(32)),
            bitmapID: ObjectIdentifier(bitmap.cgImage)
        )
    }

    public var body: some View {
        Group {
            if let animatedData,
               playAnimatedImages,
               bitmap.cgImage.width > 0,
               bitmap.cgImage.height > 0,
               resolvedIsAnimated {
                Color.clear
                    .aspectRatio(
                        CGSize(width: bitmap.cgImage.width, height: bitmap.cgImage.height),
                        contentMode: contentMode
                    )
                    .overlay {
                        HCAnimatedImageRepresentable(
                            data: animatedData,
                            still: bitmap.cgImage,
                            contentMode: contentMode
                        )
                    }
            } else if contentMode == .fill {
                bitmap.image
                    .resizable()
                    .scaledToFill()
            } else {
                bitmap.image
                    .resizable()
                    .scaledToFit()
            }
        }
        .task(id: fallbackDetectionKey) {
            guard isAnimated == nil else { return }
            detectedAnimated = nil
            guard let animatedData else {
                detectedAnimated = false
                return
            }
            let moving = await OffMainWork.run(priority: .utility) {
                HCAnimatedImageDetector.isAnimated(animatedData)
            }
            guard !Task.isCancelled else { return }
            detectedAnimated = moving
        }
    }
}

// MARK: - Thread-Safe Playback Token

final class HCAnimationRunToken: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func stop() {
        lock.withLock { stopped = true }
    }

    var isStopped: Bool {
        lock.withLock { stopped }
    }
}

// MARK: - Platform Animated Image Players

#if canImport(UIKit)

private struct HCAnimatedImageRepresentable: UIViewRepresentable {
    let data: Data
    let still: CGImage
    let contentMode: ContentMode

    func makeUIView(context: Context) -> HCAnimatedUIImageView {
        let view = HCAnimatedUIImageView(data: data, still: still)
        view.contentMode = contentMode == .fill ? .scaleAspectFill : .scaleAspectFit
        view.clipsToBounds = contentMode == .fill
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ view: HCAnimatedUIImageView, context: Context) {
        view.contentMode = contentMode == .fill ? .scaleAspectFill : .scaleAspectFit
        view.clipsToBounds = contentMode == .fill
        view.update(data: data, still: still)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: HCAnimatedUIImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: still.width, height: still.height))
    }

    static func dismantleUIView(_ view: HCAnimatedUIImageView, coordinator: ()) {
        view.stop()
    }
}

/// On-demand per-frame `UIImageView` player that starts only while attached to a window and stops
/// immediately when detached (`didMoveToWindow`).
private final class HCAnimatedUIImageView: UIImageView {
    private var data: Data
    private var run: HCAnimationRunToken?

    init(data: Data, still: CGImage) {
        self.data = data
        super.init(frame: .zero)
        self.image = UIImage(cgImage: still)
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stop()
        } else {
            start()
        }
    }

    func update(data next: Data, still: CGImage) {
        guard next != data else { return }
        data = next
        image = UIImage(cgImage: still)
        stop()
        if window != nil {
            start()
        }
    }

    func stop() {
        run?.stop()
        run = nil
    }

    private func start() {
        guard run == nil else { return }
        let token = HCAnimationRunToken()
        run = token
        let options = [kCGImageAnimationLoopCount: kCFNumberPositiveInfinity as Any] as CFDictionary
        let status = CGAnimateImageDataWithBlock(data as CFData, options) { [weak self, token] _, frame, stop in
            if token.isStopped {
                stop.pointee = true
                return
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, !token.isStopped else {
                        stop.pointee = true
                        return
                    }
                    self.image = UIImage(cgImage: frame)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !token.isStopped else { return }
                    self.image = UIImage(cgImage: frame)
                }
            }
        }
        if status != noErr {
            token.stop()
            run = nil
        }
    }
}

#elseif canImport(AppKit)

private struct HCAnimatedImageRepresentable: NSViewRepresentable {
    let data: Data
    let still: CGImage
    let contentMode: ContentMode

    func makeNSView(context: Context) -> HCAnimatedNSImageView {
        let view = HCAnimatedNSImageView(data: data, still: still)
        view.imageScaling = .scaleAxesIndependently
        return view
    }

    func updateNSView(_ view: HCAnimatedNSImageView, context: Context) {
        view.update(data: data, still: still)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: HCAnimatedNSImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: still.width, height: still.height))
    }

    static func dismantleNSView(_ view: HCAnimatedNSImageView, coordinator: ()) {
        view.stop()
    }
}

/// On-demand per-frame `NSImageView` player for macOS; pauses automatically when leaving a window.
private final class HCAnimatedNSImageView: NSImageView {
    private var data: Data
    private var run: HCAnimationRunToken?

    init(data: Data, still: CGImage) {
        self.data = data
        super.init(frame: .zero)
        self.image = NSImage(cgImage: still, size: NSSize(width: still.width, height: still.height))
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stop()
        } else {
            start()
        }
    }

    func update(data next: Data, still: CGImage) {
        guard next != data else { return }
        data = next
        image = NSImage(cgImage: still, size: NSSize(width: still.width, height: still.height))
        stop()
        if window != nil {
            start()
        }
    }

    func stop() {
        run?.stop()
        run = nil
    }

    private func start() {
        guard run == nil else { return }
        let token = HCAnimationRunToken()
        run = token
        let options = [kCGImageAnimationLoopCount: kCFNumberPositiveInfinity as Any] as CFDictionary
        let status = CGAnimateImageDataWithBlock(data as CFData, options) { [weak self, token] _, frame, stop in
            if token.isStopped {
                stop.pointee = true
                return
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, !token.isStopped else {
                        stop.pointee = true
                        return
                    }
                    self.image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !token.isStopped else { return }
                    self.image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
                }
            }
        }
        if status != noErr {
            token.stop()
            run = nil
        }
    }
}

#endif
