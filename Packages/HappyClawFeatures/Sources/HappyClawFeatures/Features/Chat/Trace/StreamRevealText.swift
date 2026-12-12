import QuartzCore
import SwiftUI
import HappyClawKit

/// A streaming reply revealed word by word at an even pace (`StreamReveal`) instead of in the bursts the
/// stream delivers. A 10 Hz timer runs only while arrived text is still hidden; the end of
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
    @ObservationIgnored private var timer: Timer?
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
        timer?.invalidate()
        timer = nil
    }

    private func publish() {
        // Copy only when the reveal moved: comparing the whole reply every tick and token was O(n) each.
        guard reveal.revision != publishedRevision else { return }
        publishedRevision = reveal.revision
        let next = String(reveal.shown)
        if next.utf8.count != shown.utf8.count || next != shown { shown = next }
    }

    private func start() {
        guard timer == nil else { return }
        // A plain timer instead of a display link: same code on iOS and macOS, and 10 Hz needs no
        // frame alignment. The tolerance lets the system coalesce wakeups.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick(at: CACurrentMediaTime()) }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick(at time: CFTimeInterval) {
        if reveal.advance(to: time) { publish() }
        if reveal.caughtUp { stop() }
    }
}
