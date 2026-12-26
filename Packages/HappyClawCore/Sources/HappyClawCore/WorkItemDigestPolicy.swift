import Foundation
import HappyClawKit

/// Action-oriented digest bucket mirroring HappyClaw server's `One Digest` grouping
/// (`needs_you` → `running` → `ready` → `problem`).
public enum WorkDigestBucket: String, CaseIterable, Identifiable, Sendable, Equatable {
    case needsYou = "needs_you"
    case running
    case ready
    case problem

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .needsYou: return "等你处理"
        case .running: return "运行中"
        case .ready: return "已完成"
        case .problem: return "异常"
        }
    }

    public var symbolName: String {
        switch self {
        case .needsYou: return "hand.raised.fill"
        case .running: return "circle.dotted"
        case .ready: return "checkmark.circle.fill"
        case .problem: return "exclamationmark.triangle.fill"
        }
    }

    public var tone: WorkItemPresentation.Tone {
        switch self {
        case .needsYou: return .warning
        case .running: return .accent
        case .ready: return .success
        case .problem: return .danger
        }
    }
}

public struct WorkDigestCounts: Sendable, Equatable {
    public let needsYou: Int
    public let running: Int
    public let ready: Int
    public let problem: Int
    public let total: Int
    public let missingEvidence: Int

    public init(
        needsYou: Int,
        running: Int,
        ready: Int,
        problem: Int,
        total: Int,
        missingEvidence: Int = 0
    ) {
        self.needsYou = needsYou
        self.running = running
        self.ready = ready
        self.problem = problem
        self.total = total
        self.missingEvidence = missingEvidence
    }

    public func count(for bucket: WorkDigestBucket) -> Int {
        switch bucket {
        case .needsYou: return needsYou
        case .running: return running
        case .ready: return ready
        case .problem: return problem
        }
    }
}

public struct WorkDigestSection: Sendable, Identifiable, Equatable {
    public let bucket: WorkDigestBucket
    public let items: [WorkItem]

    public var id: WorkDigestBucket { bucket }

    public init(bucket: WorkDigestBucket, items: [WorkItem]) {
        self.bucket = bucket
        self.items = items
    }
}

public struct WorkItemDigest: Sendable, Equatable {
    public let counts: WorkDigestCounts
    /// Non-empty sections ordered by action priority: `needsYou` → `running` → `ready` → `problem`.
    public let sections: [WorkDigestSection]

    public init(counts: WorkDigestCounts, sections: [WorkDigestSection]) {
        self.counts = counts
        self.sections = sections
    }

    public func items(for bucket: WorkDigestBucket) -> [WorkItem] {
        sections.first(where: { $0.bucket == bucket })?.items ?? []
    }
}

public extension WorkItemPolicy {
    /// Single source of truth for a work item's verification evidence status.
    static func evidenceStatus(for item: WorkItem) -> WorkEvidenceStatus {
        item.resolvedEvidenceStatus
    }

    /// Whether a delegated work item completed/reported `ready` without verification evidence.
    static func isMissingEvidence(_ item: WorkItem) -> Bool {
        item.isDelegated && evidenceStatus(for: item) == .missing
    }

    /// Maps a work item into its `One Digest` action bucket, matching `deriveDelegatedDigestBucket`
    /// in HappyClaw `shared/work-items.ts`.
    static func digestBucket(for item: WorkItem) -> WorkDigestBucket {
        let stage = effectiveStage(item)
        let trimmedStatus = item.status.trimmingCharacters(in: .whitespacesAndNewlines)
        let outcome = item.outcome?.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastReport = item.lastReport?.trimmingCharacters(in: .whitespacesAndNewlines)

        if isEnded(item) {
            if outcome == "failed" || outcome == "stopped"
                || stage == "failed" || stage == "stopped" || stage == "cancelled"
                || trimmedStatus == "failed" {
                return .problem
            }
            return .ready
        }

        let hasAttention = item.attention?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if stage == "answer" || stage == "blocked" || stage == "approval" || stage == "waiting_human"
            || lastReport == "blocked" || hasAttention {
            return .needsYou
        }

        if stage == "failed" || lastReport == "failed" {
            return .problem
        }

        return .running
    }

    /// Groups items into action-oriented `One Digest` sections (`needsYou` → `running` → `ready` → `problem`),
    /// preserving input order within each bucket and omitting empty buckets from `sections`.
    static func digest(for items: [WorkItem], workspaceJid: String? = nil) -> WorkItemDigest {
        let selectedWorkspace = workspaceJid?.trimmingCharacters(in: .whitespacesAndNewlines)
        var needsYou: [WorkItem] = []
        var running: [WorkItem] = []
        var ready: [WorkItem] = []
        var problem: [WorkItem] = []
        var missingEvidence = 0

        for item in items {
            if let selectedWorkspace, !selectedWorkspace.isEmpty, item.workspaceJid != selectedWorkspace {
                continue
            }
            if isMissingEvidence(item) {
                missingEvidence += 1
            }
            switch digestBucket(for: item) {
            case .needsYou:
                needsYou.append(item)
            case .running:
                running.append(item)
            case .ready:
                ready.append(item)
            case .problem:
                problem.append(item)
            }
        }

        let allBuckets: [(WorkDigestBucket, [WorkItem])] = [
            (.needsYou, needsYou),
            (.running, running),
            (.ready, ready),
            (.problem, problem),
        ]
        let sections = allBuckets.compactMap { bucket, bucketItems -> WorkDigestSection? in
            bucketItems.isEmpty ? nil : WorkDigestSection(bucket: bucket, items: bucketItems)
        }
        let total = needsYou.count + running.count + ready.count + problem.count
        let counts = WorkDigestCounts(
            needsYou: needsYou.count,
            running: running.count,
            ready: ready.count,
            problem: problem.count,
            total: total,
            missingEvidence: missingEvidence
        )
        return WorkItemDigest(counts: counts, sections: sections)
    }

    /// Compact human-readable badge text for a worker's model and reasoning effort
    /// (e.g. `claude-opus-4-6` + `high` → `Opus 4.6 · high`).
    static func shortModelLabel(model: String?, effort: String?) -> String? {
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let shortModel: String? = trimmedModel.isEmpty ? nil : compactModelName(trimmedModel)
        let normalizedEffort: String? = trimmedEffort.isEmpty ? nil : trimmedEffort

        switch (shortModel, normalizedEffort) {
        case let (m?, e?):
            return "\(m) · \(e)"
        case let (m?, nil):
            return m
        case let (nil, e?):
            return "推理 \(e)"
        case (nil, nil):
            return nil
        }
    }

    private static func compactModelName(_ raw: String) -> String {
        let withoutContextTag: String = {
            if raw.lowercased().hasSuffix("[1m]") {
                return String(raw.dropLast(4))
            }
            return raw
        }()
        let stripped = withoutContextTag.hasPrefix("claude-")
            ? String(withoutContextTag.dropFirst("claude-".count))
            : withoutContextTag
        let parts = stripped.split(separator: "-")
        guard let first = parts.first else { return raw }
        let lowerFirst = first.lowercased()
        if lowerFirst == "opus" || lowerFirst == "sonnet" || lowerFirst == "haiku" {
            let family = first.prefix(1).uppercased() + first.dropFirst().lowercased()
            let versionTokens = parts.dropFirst().prefix(2).filter { token in
                // Exclude 8-digit release dates like `20250514`.
                token.count < 8 && token.allSatisfy { $0.isNumber || $0 == "." }
            }
            if !versionTokens.isEmpty {
                return "\(family) \(versionTokens.joined(separator: "."))"
            }
            return family
        }
        return raw
    }
}
