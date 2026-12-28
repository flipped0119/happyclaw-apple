import SwiftUI
import Testing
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
}
