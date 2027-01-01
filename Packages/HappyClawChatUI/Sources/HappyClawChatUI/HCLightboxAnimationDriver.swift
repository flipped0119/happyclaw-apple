import CoreGraphics
import Foundation
import ImageIO

/// Reusable frame-by-frame animation driver for lightbox image views (`UIImageView` / `NSImageView`).
/// Starts only when attached to a window, active on screen, and permitted by `accessibilityPlayAnimatedImages`.
@MainActor
final class HCLightboxAnimationDriver {
    private var activeData: Data?
    private var run: HCAnimationRunToken?

    func sync(
        data: Data?,
        isAnimated: Bool,
        isActivePage: Bool,
        playAnimatedImages: Bool,
        inWindow: Bool,
        applyFrame: @escaping @MainActor (CGImage) -> Void,
        restoreStill: @escaping @MainActor () -> Void
    ) {
        let shouldPlay = isAnimated && isActivePage && playAnimatedImages && inWindow && data != nil
        guard shouldPlay, let data else {
            if run != nil {
                stop()
                restoreStill()
            }
            activeData = nil
            return
        }
        if run != nil, activeData == data {
            return
        }
        stop()
        activeData = data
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
                    guard self != nil, !token.isStopped else {
                        stop.pointee = true
                        return
                    }
                    applyFrame(frame)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard self != nil, !token.isStopped else { return }
                    applyFrame(frame)
                }
            }
        }
        if status != noErr {
            token.stop()
            run = nil
            activeData = nil
            restoreStill()
        }
    }

    func stop() {
        run?.stop()
        run = nil
    }
}
