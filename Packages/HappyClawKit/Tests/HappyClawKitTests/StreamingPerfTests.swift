import Testing
import Foundation
@testable import HappyClawKit

@Suite("Streaming hot paths")
struct StreamingPerfTests {
    @Test("partialTextCount follows text deltas, snapshots and reset")
    func runningCount() {
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "你好，"), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "world 👋"), nowMs: 1100)
        #expect(reducer.partialTextCount == reducer.partialText.count)
        #expect(reducer.partialTextCount == 10)
        reducer.reset()
        #expect(reducer.partialTextCount == 0)
    }

    @Test("Thinking deltas append in place and the title comes from the first non-empty line")
    func thinkingAppend() {
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 1000)
        for part in ["\n\n**Plan", "ning the fix**\nstep one", " and two\n# more"] {
            reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: part), nowMs: 1100)
        }
        let step = reducer.steps.last { $0.kind == .thinking }
        #expect(step?.text == "\n\n**Planning the fix**\nstep one and two\n# more")
        #expect(step?.title == "Planning the fix")
        #expect(StreamTurnReducer.extractThinkingTitle(from: "  \n \n") == nil)
        #expect(StreamTurnReducer.extractThinkingTitle(from: "#\n**\nreal") == "real")
    }

    @Test("Reveal revision moves only when what is shown may change")
    func revealRevision() {
        var reveal = StreamReveal()
        let start = reveal.revision
        reveal.receive("", at: 0)
        #expect(reveal.revision == start)
        reveal.receive("Hello there, a reply ", at: 0)
        reveal.receive("Hello there, a reply ", at: 0.05) // same text: no work
        let beforeAdvance = reveal.revision
        reveal.advance(to: 0.1)
        #expect(reveal.revision != beforeAdvance)
        let afterAdvance = reveal.revision
        reveal.receive(reveal.text + "grows", at: 0.15) // continuation: shown part unchanged
        #expect(reveal.revision == afterAdvance)
        reveal.receive("Something else entirely", at: 0.2)
        #expect(reveal.revision != afterAdvance)
        #expect(reveal.shown == reveal.text[...])
    }
}

@Suite("Reconnect backoff and User-Agent")
struct BackoffAndUserAgentTests {
    @Test("Backoff resets only after a connection stayed up 10 s")
    func backoffReset() {
        #expect(!HappyClawWebSocketClient.shouldResetBackoff(aliveFor: .seconds(9)))
        #expect(!HappyClawWebSocketClient.shouldResetBackoff(aliveFor: .milliseconds(200)))
        #expect(HappyClawWebSocketClient.shouldResetBackoff(aliveFor: .seconds(10)))
        #expect(HappyClawWebSocketClient.shouldResetBackoff(aliveFor: .seconds(45)))
    }

    @Test("User-Agent names platform, app version and OS version")
    func userAgent() {
        let os = OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 0)
        #expect(HCUserAgent.make(platform: "iOS", appVersion: "1.2", osVersion: os) == "HappyClaw-iOS/1.2 (iOS 27.1.0)")
        #expect(HCUserAgent.make(platform: "macOS", appVersion: nil, osVersion: os) == "HappyClaw-macOS/0 (macOS 27.1.0)")
        #expect(HCUserAgent.value.hasPrefix("HappyClaw-"))
    }
}

@Suite("Network interface change detection")
struct NetworkInterfaceChangeTests {
    @Test("Only a satisfied → satisfied path on a different interface reports a change")
    func decision() {
        typealias M = HCNetworkPathMonitor
        #expect(M.shouldNotifyInterfaceChanged(isInitialPath: false, wasSatisfied: true, satisfied: true, previousKey: "Wi-Fi|en0", newKey: "蜂窝网络|pdp_ip0"))
        #expect(M.shouldNotifyInterfaceChanged(isInitialPath: false, wasSatisfied: true, satisfied: true, previousKey: "Wi-Fi|en0", newKey: "Wi-Fi|utun3"))
        #expect(!M.shouldNotifyInterfaceChanged(isInitialPath: false, wasSatisfied: true, satisfied: true, previousKey: "Wi-Fi|en0", newKey: "Wi-Fi|en0"))
        #expect(!M.shouldNotifyInterfaceChanged(isInitialPath: true, wasSatisfied: true, satisfied: true, previousKey: "", newKey: "Wi-Fi|en0"))
        #expect(!M.shouldNotifyInterfaceChanged(isInitialPath: false, wasSatisfied: false, satisfied: true, previousKey: "", newKey: "Wi-Fi|en0"))
        #expect(!M.shouldNotifyInterfaceChanged(isInitialPath: false, wasSatisfied: true, satisfied: false, previousKey: "Wi-Fi|en0", newKey: ""))
        #expect(M.interfaceChangeDebounce == .milliseconds(500))
    }
}
