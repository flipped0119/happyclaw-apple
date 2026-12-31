import Foundation
import Testing
@testable import HappyClawKit

@Suite("Shared Formatter Concurrency & Accuracy")
struct SharedFormatterConcurrencyTests {
    @Test("SessionOrdering.TimestampParser parses fractional and plain ISO-8601 safely under concurrency")
    func timestampParserConcurrent() async {
        let fractional = "2026-12-31T08:30:45.250Z"
        let plain = "2026-12-31T08:30:45Z"
        let baseline = SessionOrdering.TimestampParser()
        let expectedFractional = baseline.parse(fractional)
        let expectedPlain = baseline.parse(plain)
        #expect(expectedFractional > 0)
        #expect(abs((expectedFractional - expectedPlain) - 0.25) < 0.001)
        #expect(baseline.parse("not-a-timestamp") == 0)
        #expect(baseline.parse("") == 0)

        struct ParseResult: Sendable {
            let fractional: TimeInterval
            let plain: TimeInterval
        }

        let results = await withTaskGroup(of: ParseResult.self, returning: [ParseResult].self) { group in
            for _ in 0 ..< 32 {
                group.addTask {
                    let parser = SessionOrdering.TimestampParser()
                    return ParseResult(
                        fractional: parser.parse(fractional),
                        plain: parser.parse(plain)
                    )
                }
            }
            var collected: [ParseResult] = []
            for await item in group {
                collected.append(item)
            }
            return collected
        }

        #expect(results.count == 32)
        for item in results {
            #expect(item.fractional == expectedFractional)
            #expect(item.plain == expectedPlain)
        }
    }

    @Test("TurnTraceData.resolvedSteps uses shared ISO-8601 parser for createdAt fallback")
    func turnTraceISO8601Fallback() throws {
        let json = """
        {
          "turn_id": "turn-1",
          "created_at": "2026-12-31T08:30:45.500Z",
          "trace": [
            { "id": "ev-1", "kind": "tool", "tool_name": "read_file" }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(TurnTraceData.self, from: Data(json.utf8))
        let steps = decoded.resolvedSteps
        #expect(steps.count == 1)
        let expectedMs = SessionOrdering.TimestampParser().parse("2026-12-31T08:30:45.500Z") * 1000
        #expect(abs(steps[0].at - expectedMs) < 1.0)
    }

    @Test("HappyClawAPIError.parseRetryAfterHeader parses HTTP-dates safely under concurrency")
    func retryAfterHTTPDateConcurrent() async {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let header = "Tue, 14 Nov 2023 22:14:20 GMT" // 60 seconds after 1_700_000_000 (22:13:20 GMT)
        let expected = HappyClawAPIError.parseRetryAfterHeader(header, now: now)
        #expect(expected == 60)

        let results = await withTaskGroup(of: TimeInterval?.self, returning: [TimeInterval?].self) { group in
            for _ in 0 ..< 24 {
                group.addTask {
                    HappyClawAPIError.parseRetryAfterHeader(header, now: now)
                }
            }
            var out: [TimeInterval?] = []
            for await val in group { out.append(val) }
            return out
        }
        #expect(results.count == 24)
        #expect(results.allSatisfy { $0 == 60 })
    }
}
