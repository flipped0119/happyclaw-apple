import Foundation

public struct UsageModelStat: Codable, Sendable, Identifiable, Equatable {
    public var id: String { model }
    public let model: String
    public let inputTokens: Int
    public let outputTokens: Int
    public let costUSD: Double?

    public var totalTokens: Int { inputTokens + outputTokens }

    public init(model: String, inputTokens: Int, outputTokens: Int, costUSD: Double? = nil) {
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.costUSD = costUSD
    }
}

public struct UsageSourceStat: Codable, Sendable, Identifiable, Equatable {
    public var id: String { source }
    public let source: String
    public let inputTokens: Int
    public let outputTokens: Int
    public let costUSD: Double?

    public var totalTokens: Int { inputTokens + outputTokens }

    public init(source: String, inputTokens: Int, outputTokens: Int, costUSD: Double? = nil) {
        self.source = source
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.costUSD = costUSD
    }
}

public struct UsageSummary: Codable, Sendable, Equatable {
    public let totalTokens: Int
    public let totalRequests: Int
    @LossyOptional public var cacheHitRate: Double?
    @LossyOptional public var estimatedCostUSD: Double?
    @DefaultEmpty public var byModel: [UsageModelStat]
    @DefaultEmpty public var bySource: [UsageSourceStat]

    public init(
        totalTokens: Int,
        totalRequests: Int,
        cacheHitRate: Double? = nil,
        estimatedCostUSD: Double? = nil,
        byModel: [UsageModelStat] = [],
        bySource: [UsageSourceStat] = []
    ) {
        self.totalTokens = totalTokens
        self.totalRequests = totalRequests
        self._cacheHitRate = LossyOptional(wrappedValue: cacheHitRate)
        self._estimatedCostUSD = LossyOptional(wrappedValue: estimatedCostUSD)
        self._byModel = DefaultEmpty(wrappedValue: byModel)
        self._bySource = DefaultEmpty(wrappedValue: bySource)
    }
}

/// Production stats can use either token-count naming scheme in the nested summary.
struct UsageStatsTotals: Decodable {
    let inputTokens: Int?
    let outputTokens: Int?
    let totalTokens: Int?
    let totalInputTokens: Int?
    let totalOutputTokens: Int?
    let cacheReadTokens: Int?
    let cacheCreationTokens: Int?
    let runCount: Int?
    let totalMessages: Int?
    let totalCostUSD: Double?
    let providerEstimatedCostUSD: Double?

    func summary(
        fallbackHitRate: Double?,
        byModel: [UsageModelStat],
        bySource: [UsageSourceStat]
    ) -> UsageSummary {
        let input = totalInputTokens ?? inputTokens ?? 0
        let output = totalOutputTokens ?? outputTokens ?? 0
        let reads = cacheReadTokens ?? 0
        let denominator = input + reads + (cacheCreationTokens ?? 0)
        return UsageSummary(
            totalTokens: totalTokens ?? (input + output),
            totalRequests: runCount ?? totalMessages ?? 0,
            cacheHitRate: denominator > 0 ? Double(reads) / Double(denominator) : fallbackHitRate,
            estimatedCostUSD: totalCostUSD ?? providerEstimatedCostUSD,
            byModel: byModel,
            bySource: bySource
        )
    }
}
