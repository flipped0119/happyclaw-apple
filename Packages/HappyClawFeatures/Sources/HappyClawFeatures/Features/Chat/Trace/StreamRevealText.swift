import QuartzCore
import SwiftUI
import HappyClawKit

/// A streaming reply revealed word by word at an even pace (`StreamReveal`) instead of in the bursts the
/// stream delivers. A display link at about 10 Hz runs only while arrived text is still hidden; the end of
/// the stream and Reduce Motion show everything at once.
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
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var target: Target?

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
        link?.invalidate()
        link = nil
        target = nil
    }

    private func publish() {
        let next = String(reveal.shown)
        if next != shown { shown = next }
    }

    private func start() {
        guard link == nil else { return }
        let target = Target { [weak self] time in self?.tick(at: time) }
        #if os(macOS)
        // macOS has no screen-independent display link here; show the text as it arrives.
        finish()
        return
        #else
        let link = CADisplayLink(target: target, selector: #selector(Target.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 10)
        link.add(to: .main, forMode: .common)
        self.target = target
        self.link = link
        #endif
    }

    private func tick(at time: CFTimeInterval) {
        if reveal.advance(to: time) { publish() }
        if reveal.caughtUp { stop() }
    }

    /// Breaks the display link's strong reference to its target.
    @MainActor
    private final class Target: NSObject {
        let onTick: (CFTimeInterval) -> Void
        init(_ onTick: @escaping (CFTimeInterval) -> Void) { self.onTick = onTick }
        #if !os(macOS)
        @objc func tick(_ link: CADisplayLink) { onTick(link.targetTimestamp) }
        #endif
    }
}
