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
struct StreamRevealText: View {
    let text: String
    let isStreaming: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var driver = StreamRevealDriver()

    var body: some View {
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
final class StreamRevealDriver {
    private(set) var shown = ""
    @ObservationIgnored private var reveal = StreamReveal()
    @ObservationIgnored private var ticker: StreamFrameTicker?
    @ObservationIgnored private var publishedRevision: Int?

    func receive(_ text: String, revealing: Bool) {
        reveal.receive(text, at: CACurrentMediaTime())
        if !revealing { reveal.finish() }
        publish()
        if reveal.caughtUp { stop() } else { start() }
    }

    func finish() {
        reveal.finish()
        publish()
        stop()
    }

    func stop() {
        ticker?.invalidate()
        ticker = nil
    }

    private func publish() {
        // Copy only when the reveal moved: comparing the whole reply every tick and token was O(n) each.
        guard reveal.revision != publishedRevision else { return }
        publishedRevision = reveal.revision
        let next = String(reveal.shown)
        if next.utf8.count != shown.utf8.count || next != shown { shown = next }
    }

    private func start() {
        guard ticker == nil else { return }
        ticker = StreamFrameTicker { [weak self] time in self?.tick(at: time) }
    }

    private func tick(at time: CFTimeInterval) {
        if reveal.advance(to: time) { publish() }
        if reveal.caughtUp { stop() }
    }
}

/// Calls `onFrame` on the main thread once per display frame until invalidated: a display link where the platform
/// gives one (the main screen's on the Mac), otherwise a 60 Hz timer.
@MainActor
final class StreamFrameTicker: NSObject {
    private let onFrame: (CFTimeInterval) -> Void
    private var link: CADisplayLink?
    private var timer: Timer?

    init(onFrame: @escaping (CFTimeInterval) -> Void) {
        self.onFrame = onFrame
        super.init()
        if let link = Self.makeDisplayLink(target: self, selector: #selector(step(_:))) {
            link.add(to: .main, forMode: .common)
            self.link = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.onFrame(CACurrentMediaTime()) }
            }
            timer.tolerance = 0.004
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    @objc private func step(_ link: CADisplayLink) {
        onFrame(link.targetTimestamp)
    }

    func invalidate() {
        link?.invalidate()
        link = nil
        timer?.invalidate()
        timer = nil
    }

    private static func makeDisplayLink(target: Any, selector: Selector) -> CADisplayLink? {
        #if canImport(UIKit)
        return CADisplayLink(target: target, selector: selector)
        #elseif canImport(AppKit)
        return NSScreen.main?.displayLink(target: target, selector: selector)
        #else
        return nil
        #endif
    }
}
