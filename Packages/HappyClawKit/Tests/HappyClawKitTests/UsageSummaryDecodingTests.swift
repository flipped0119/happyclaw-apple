import Foundation
import Testing
@testable import HappyClawKit

@Suite("Usage stats")
struct UsageSummaryDecodingTests {
    private func fetch(_ body: String) async throws -> UsageSummary {
        let transport = StubHTTPTransport { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/api/usage/stats")
            return StubHTTPTransport.response(for: request, body: body)
        }
        let url = try #require(URL(string: "https://hc.example"))
        return try await HappyClawAPIClient(baseURL: url, sessionToken: "tok", transport: transport).fetchUsageSummary()
    }

    @Test("Breakdown groups source independently from model, including rows without a model")
    func productionBreakdown() async throws {
        let usage = try await fetch("""
        {
          "summary": {"totalInputTokens": 30, "totalOutputTokens": 10, "runCount": 3},
          "breakdown": [
            {"source":"memory_dream","model":"small","input_tokens":10,"output_tokens":4,"cost_usd":0.25},
            {"source":"chat","model":"small","input_tokens":5,"output_tokens":1},
            {"source":"memory_dream","input_tokens":15,"output_tokens":5,"provider_estimated_cost_usd":0.5}
          ]
        }
        """)
        #expect(usage.totalTokens == 40)
        #expect(usage.totalRequests == 3)
        #expect(usage.bySource == [
            UsageSourceStat(source: "memory_dream", inputTokens: 25, outputTokens: 9, costUSD: 0.75),
            UsageSourceStat(source: "chat", inputTokens: 5, outputTokens: 1)
        ])
        #expect(usage.byModel == [UsageModelStat(model: "small", inputTokens: 15, outputTokens: 5, costUSD: 0.25)])
    }

    @Test("Older breakdowns and cached summaries without source data remain readable")
    func legacyUsage() async throws {
        let usage = try await fetch("""
        {"summary":{"inputTokens":5,"outputTokens":2},
         "breakdown":[{"model":"small","input_tokens":5,"output_tokens":2}]}
        """)
        #expect(usage.bySource.isEmpty)
        #expect(usage.byModel.first?.totalTokens == 7)
        let cached = Data(#"{"totalTokens":7,"totalRequests":1,"byModel":[]}"#.utf8)
        let decoded = try JSONDecoder().decode(UsageSummary.self, from: cached)
        #expect(decoded.bySource.isEmpty)
    }

    @Test("Flat responses accept source stats and tolerate a malformed optional breakdown")
    func flatUsage() async throws {
        let summary = UsageSummary(totalTokens: 7, totalRequests: 1, bySource: [
            UsageSourceStat(source: "chat", inputTokens: 5, outputTokens: 2)
        ])
        let encoded = try JSONEncoder().encode(summary)
        let fetched = try await fetch(String(decoding: encoded, as: UTF8.self))
        #expect(fetched == summary)
        let malformed = #"{"totalTokens":7,"totalRequests":1,"bySource":"unknown"}"#
        let decoded = try JSONDecoder().decode(UsageSummary.self, from: Data(malformed.utf8))
        #expect(decoded.bySource.isEmpty)
        let recovered = try await fetch(malformed)
        #expect(recovered == decoded)
    }
}
