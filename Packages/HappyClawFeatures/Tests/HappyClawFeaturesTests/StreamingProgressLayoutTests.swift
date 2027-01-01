import Foundation
import SwiftUI
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

@MainActor
struct StreamingProgressLayoutTests {
    private func height(of view: some View) throws -> Int {
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(width: 280, height: nil)
        return try #require(renderer.cgImage?.height)
    }

    @Test func progressGrowsBeyondTwoLines() throws {
        func reducer(_ text: String) -> StreamTurnReducer {
            var value = StreamTurnReducer()
            value.apply(StreamEventPayload(eventType: "status", statusText: text))
            return value
        }
        let short = reducer("检索中\n正在读取")
        let long = reducer("检索中\n正在读取\n正在合并\n等待验证")
        let shortTurn = try height(of: StreamingTurnRow(reducer: short))
        let longTurn = try height(of: StreamingTurnRow(reducer: long))
        #expect(longTurn > shortTurn)
        let shortBar = try height(of: RunStatusBar(status: ChatLiveRunStatusState(reducer: short)))
        let longBar = try height(of: RunStatusBar(status: ChatLiveRunStatusState(reducer: long)))
        #expect(longBar > shortBar)
        // Floating overlay remains bounded for oversized multi-line server statuses.
        let huge = reducer((1...20).map { "步骤 \($0)" }.joined(separator: "\n"))
        let hugeBar = try height(of: RunStatusBar(status: ChatLiveRunStatusState(reducer: huge)))
        #expect(hugeBar == longBar)
    }

    @Test("StreamingTurnRow fills full proposed column width with short thinking and collapsed steps (FLP-478)")
    func streamingTurnRowFillsFullColumnWidth() throws {
        let suite = "streaming-progress-layout-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession()

        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "简短思考"))
        for idx in 1...3 {
            reducer.apply(StreamEventPayload(
                eventType: "tool_use_start",
                toolUseId: "tool-\(idx)",
                toolName: "Grep",
                toolInputSummary: "步骤 \(idx)"
            ))
            reducer.apply(StreamEventPayload(
                eventType: "tool_result",
                toolUseId: "tool-\(idx)",
                toolName: "Grep",
                toolResultPreview: "ok",
                isError: false
            ))
        }
        let proposedWidth: CGFloat = 360
        let view = StreamingTurnRow(reducer: reducer)
            .environment(env.activeStore)
            .environment(scene)
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(width: proposedWidth, height: nil)
        let image = try #require(renderer.cgImage)
        let renderedWidth = CGFloat(image.width) / renderer.scale
        #expect(renderedWidth >= proposedWidth - 1)
    }
}
