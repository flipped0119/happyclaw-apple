import QuartzCore
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import SwiftUI
import HappyClawKit

/// A streaming reply revealed word by word at an even pace (`StreamReveal`) instead of in the bursts the
/// stream delivers. A display-link ticker runs only while arrived text is still hidden, so each word appears on
/// the next frame instead of in 100 ms steps (visible as stutter on 120–160 Hz displays); `shown` only changes at
/// word ends, and only the open Markdown block re-lays out. The end of the stream and Reduce Motion show
/// everything at once.
public struct StreamRevealText: View {
    public let text: String
    public let isStreaming: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var driver = StreamRevealDriver()

    public init(text: String, isStreaming: Bool) {
        self.text = text
        self.isStreaming = isStreaming
    }

    public var body: some View {
        MarkdownProseText(content: driver.shown, allowSelection: false, isStreaming: true)
            .onChange(of: text, initial: true) { _, new in
                driver.receive(new, revealing: isStreaming && !reduceMotion)
            }
            .onChange(of: isStreaming) { _, streaming in
                if !streaming { driver.finish() }
            }
            .onChange(of: reduceMotion) { _, reduce in
                if reduce { driver.finish() }
            }
            .onDisappear { driver.stop() }
    }
}

@MainActor
@Observable
public final class StreamRevealDriver {
    public private(set) var shown = ""
    @ObservationIgnored private var reveal = StreamReveal()
    @ObservationIgnored private let pacer: HCStreamPacer

    public init(pacer: HCStreamPacer = .shared) {
        self.pacer = pacer
    }
    @ObservationIgnored private var ticker: StreamFrameTicker?
    public var isTicking: Bool { ticker?.isRunning == true }
    @ObservationIgnored private var publishedRevision: Int?
    @ObservationIgnored private var lastPublishAt: CFTimeInterval?
    @ObservationIgnored private var holdsPacerMonitor = false

    public func receive(_ text: String, revealing: Bool, at now: CFTimeInterval = CACurrentMediaTime()) {
        reveal.receive(text, at: now)
        if !revealing {
            reveal.finish()
            publish(at: now)
            stop()
            return
        }
        if shown.isEmpty || pacer.shouldPublish(at: now, lastPublishAt: lastPublishAt) || reveal.caughtUp {
            publish(at: now)
        }
        if reveal.caughtUp { stop() } else { start() }
    }

    public func finish(at now: CFTimeInterval = CACurrentMediaTime()) {
        reveal.finish()
        publish(at: now)
        stop()
    }

    public func stop() {
        ticker?.invalidate()
        ticker = nil
        if holdsPacerMonitor {
            holdsPacerMonitor = false
            pacer.releaseRunLoopMonitor()
        }
    }

    /// Advances the driver deterministically at `time` (used by display-link frames and unit tests).
    public func step(at time: CFTimeInterval) {
        tick(at: time)
    }

    private func publish(at time: CFTimeInterval) {
        // Copy only when the reveal moved: comparing the whole reply every tick and token was O(n) each.
        guard reveal.revision != publishedRevision else { return }
        publishedRevision = reveal.revision
        let next = String(reveal.shown)
        if next.utf8.count != shown.utf8.count || next != shown {
            shown = next
            lastPublishAt = time
        }
    }

    private func start() {
        guard ticker == nil else { return }
        if !holdsPacerMonitor {
            holdsPacerMonitor = true
            pacer.acquireRunLoopMonitor()
        }
        let pacerRef = pacer
        // The ticker holds the driver weakly and releases its monitor ref if the driver deallocates.
        ticker = StreamFrameTicker { [weak self] time in
            guard let self else {
                pacerRef.releaseRunLoopMonitor()
                return false
            }
            self.tick(at: time)
            return true
        }
    }

    private func tick(at time: CFTimeInterval) {
        guard pacer.shouldPublish(at: time, lastPublishAt: lastPublishAt) else { return }
        let perf = HCPerf.begin(.streamReveal)
        defer { HCPerf.end(perf) }
        let maxStep = pacer.isThrottled(at: time)
            ? HCStreamPacerState.throttledInterval
            : StreamReveal.maxStep
        if reveal.advance(to: time, maxStep: maxStep) {
            publish(at: time)
        }
        if reveal.caughtUp { stop() }
    }
}

/// Calls `onFrame` on the main thread once per display frame (at most 60 a second: a word reveal gains nothing
/// from more, and fewer wakeups save power) until invalidated or `onFrame` returns false. A display link where the
/// platform gives one (on the Mac, the key window's screen), otherwise a 60 Hz timer.
@MainActor
public final class StreamFrameTicker: NSObject {
    private let onFrame: (CFTimeInterval) -> Bool
    private var link: CADisplayLink?
    private var timer: Timer?

    public var isRunning: Bool { link != nil || timer != nil }

    public init(onFrame: @escaping (CFTimeInterval) -> Bool) {
        self.onFrame = onFrame
        super.init()
        if let link = Self.makeDisplayLink(target: self, selector: #selector(step(_:))) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            self.link = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.frame(at: CACurrentMediaTime()) }
            }
            timer.tolerance = 0.004
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    @objc private func step(_ link: CADisplayLink) {
        frame(at: link.targetTimestamp)
    }

    public func frame(at time: CFTimeInterval) {
        if !onFrame(time) { invalidate() }
    }

    public func invalidate() {
        link?.invalidate()
        link = nil
        timer?.invalidate()
        timer = nil
    }

    private static func makeDisplayLink(target: Any, selector: Selector) -> CADisplayLink? {
        #if canImport(UIKit)
        return CADisplayLink(target: target, selector: selector)
        #elseif canImport(AppKit)
        return (NSApp?.keyWindow?.screen ?? NSScreen.main)?.displayLink(target: target, selector: selector)
        #else
        return nil
        #endif
    }
}
