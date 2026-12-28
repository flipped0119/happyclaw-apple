import Foundation

// MARK: - Workspace Memory Auto Dream (/api/memory/workspaces/:workspaceJid/dream)

public enum MemoryDreamMode: String, Codable, Sendable, Equatable {
    case auto
    case propose
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self = MemoryDreamMode(rawValue: raw) ?? .unknown
    }
}

public enum MemoryDreamRunStatus: String, Codable, Sendable, Equatable {
    case running
    case changed
    case noChange = "no_change"
    case blocked
    case failed
    case dryRun = "dry_run"
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self = MemoryDreamRunStatus(rawValue: raw) ?? .unknown
    }
}

public enum MemoryDreamUndoState: String, Codable, Sendable, Equatable {
    case none
    case available
    case undone
    case conflict
    case expired
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self = MemoryDreamUndoState(rawValue: raw) ?? .unknown
    }
}

public struct MemoryDreamConfig: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let mode: MemoryDreamMode
    public let minHours: Int
    public let minSessions: Int
    public let modelConfigId: String?
    public let model: String?

    public init(
        enabled: Bool = false,
        mode: MemoryDreamMode = .propose,
        minHours: Int = 24,
        minSessions: Int = 3,
        modelConfigId: String? = nil,
        model: String? = nil
    ) {
        self.enabled = enabled
        self.mode = mode
        self.minHours = minHours
        self.minSessions = minSessions
        self.modelConfigId = Self.normalized(modelConfigId)
        self.model = Self.normalized(model)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    enum CodingKeys: String, CodingKey {
        case enabled, mode, minHours, minSessions, modelConfigId, model
        case modelConfigIdSnake = "model_config_id"
        case minHoursSnake = "min_hours"
        case minSessionsSnake = "min_sessions"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        mode = (try? c.decodeIfPresent(MemoryDreamMode.self, forKey: .mode)) ?? .propose
        modelConfigId = Self.normalized(try? c.decode(String.self, forKey: .modelConfigId))
            ?? Self.normalized(try? c.decode(String.self, forKey: .modelConfigIdSnake))
        model = Self.normalized(try? c.decode(String.self, forKey: .model))
        minHours = (try? c.decodeIfPresent(Int.self, forKey: .minHours))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .minHoursSnake))
            ?? 24
        minSessions = (try? c.decodeIfPresent(Int.self, forKey: .minSessions))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .minSessionsSnake))
            ?? 3
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(modelConfigId, forKey: .modelConfigId)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(mode, forKey: .mode)
        try c.encode(minHours, forKey: .minHours)
        try c.encode(minSessions, forKey: .minSessions)
    }
}

public struct MemoryDreamStateSnapshot: Codable, Sendable, Equatable {
    public let lastConsolidatedAt: String?
    public let lastMessageTimestamp: String?
    public let lastStoreRevision: Int
    public let lastStatus: MemoryDreamRunStatus?
    public let lastReason: String?
    public let lastRunId: String?
    public let running: Bool

    public init(
        lastConsolidatedAt: String? = nil,
        lastMessageTimestamp: String? = nil,
        lastStoreRevision: Int = 0,
        lastStatus: MemoryDreamRunStatus? = nil,
        lastReason: String? = nil,
        lastRunId: String? = nil,
        running: Bool = false
    ) {
        self.lastConsolidatedAt = lastConsolidatedAt
        self.lastMessageTimestamp = lastMessageTimestamp
        self.lastStoreRevision = lastStoreRevision
        self.lastStatus = lastStatus
        self.lastReason = lastReason
        self.lastRunId = lastRunId
        self.running = running
    }

    enum CodingKeys: String, CodingKey {
        case lastConsolidatedAt, lastMessageTimestamp, lastStoreRevision, lastStatus, lastReason, lastRunId, running
        case lastConsolidatedAtSnake = "last_consolidated_at"
        case lastMessageTimestampSnake = "last_message_timestamp"
        case lastStoreRevisionSnake = "last_store_revision"
        case lastStatusSnake = "last_status"
        case lastReasonSnake = "last_reason"
        case lastRunIdSnake = "last_run_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lastConsolidatedAt = (try? c.decodeIfPresent(String.self, forKey: .lastConsolidatedAt))
            ?? (try? c.decodeIfPresent(String.self, forKey: .lastConsolidatedAtSnake))
        lastMessageTimestamp = (try? c.decodeIfPresent(String.self, forKey: .lastMessageTimestamp))
            ?? (try? c.decodeIfPresent(String.self, forKey: .lastMessageTimestampSnake))
        lastStoreRevision = (try? c.decodeIfPresent(Int.self, forKey: .lastStoreRevision))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .lastStoreRevisionSnake))
            ?? 0
        lastStatus = (try? c.decodeIfPresent(MemoryDreamRunStatus.self, forKey: .lastStatus))
            ?? (try? c.decodeIfPresent(MemoryDreamRunStatus.self, forKey: .lastStatusSnake))
        lastReason = (try? c.decodeIfPresent(String.self, forKey: .lastReason))
            ?? (try? c.decodeIfPresent(String.self, forKey: .lastReasonSnake))
        lastRunId = (try? c.decodeIfPresent(String.self, forKey: .lastRunId))
            ?? (try? c.decodeIfPresent(String.self, forKey: .lastRunIdSnake))
        running = (try? c.decodeIfPresent(Bool.self, forKey: .running)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(lastConsolidatedAt, forKey: .lastConsolidatedAt)
        try c.encodeIfPresent(lastMessageTimestamp, forKey: .lastMessageTimestamp)
        try c.encode(lastStoreRevision, forKey: .lastStoreRevision)
        try c.encodeIfPresent(lastStatus, forKey: .lastStatus)
        try c.encodeIfPresent(lastReason, forKey: .lastReason)
        try c.encodeIfPresent(lastRunId, forKey: .lastRunId)
        try c.encode(running, forKey: .running)
    }
}

public struct MemoryDreamGateDecision: Codable, Sendable, Equatable {
    public let allowed: Bool
    public let reason: String?
    public let nextEligibleAt: String?

    public init(allowed: Bool = false, reason: String? = nil, nextEligibleAt: String? = nil) {
        self.allowed = allowed
        self.reason = reason
        self.nextEligibleAt = nextEligibleAt
    }

    enum CodingKeys: String, CodingKey {
        case allowed, reason, nextEligibleAt
        case nextEligibleAtSnake = "next_eligible_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allowed = (try? c.decodeIfPresent(Bool.self, forKey: .allowed)) ?? false
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
        nextEligibleAt = (try? c.decodeIfPresent(String.self, forKey: .nextEligibleAt))
            ?? (try? c.decodeIfPresent(String.self, forKey: .nextEligibleAtSnake))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(allowed, forKey: .allowed)
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encodeIfPresent(nextEligibleAt, forKey: .nextEligibleAt)
    }
}

public struct MemoryDreamMetrics: Codable, Sendable, Equatable {
    public let activeMemoryCount: Int
    public let directoryChars: Int
    public let directoryMaxEntries: Int
    public let directoryMaxChars: Int
    public let currentStoreRevision: Int
    public let pendingSessions: Int
    public let pendingOwnerMessages: Int
    public let workspaceBusy: Bool
    public let gate: MemoryDreamGateDecision?

    public init(
        activeMemoryCount: Int = 0,
        directoryChars: Int = 0,
        directoryMaxEntries: Int = 200,
        directoryMaxChars: Int = 25_000,
        currentStoreRevision: Int = 0,
        pendingSessions: Int = 0,
        pendingOwnerMessages: Int = 0,
        workspaceBusy: Bool = false,
        gate: MemoryDreamGateDecision? = nil
    ) {
        self.activeMemoryCount = activeMemoryCount
        self.directoryChars = directoryChars
        self.directoryMaxEntries = directoryMaxEntries
        self.directoryMaxChars = directoryMaxChars
        self.currentStoreRevision = currentStoreRevision
        self.pendingSessions = pendingSessions
        self.pendingOwnerMessages = pendingOwnerMessages
        self.workspaceBusy = workspaceBusy
        self.gate = gate
    }

    enum CodingKeys: String, CodingKey {
        case activeMemoryCount, directoryChars, directoryMaxEntries, directoryMaxChars
        case currentStoreRevision, pendingSessions, pendingOwnerMessages, workspaceBusy, gate
        case activeMemoryCountSnake = "active_memory_count"
        case directoryCharsSnake = "directory_chars"
        case directoryMaxEntriesSnake = "directory_max_entries"
        case directoryMaxCharsSnake = "directory_max_chars"
        case currentStoreRevisionSnake = "current_store_revision"
        case pendingSessionsSnake = "pending_sessions"
        case pendingOwnerMessagesSnake = "pending_owner_messages"
        case workspaceBusySnake = "workspace_busy"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        activeMemoryCount = (try? c.decodeIfPresent(Int.self, forKey: .activeMemoryCount))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .activeMemoryCountSnake))
            ?? 0
        directoryChars = (try? c.decodeIfPresent(Int.self, forKey: .directoryChars))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .directoryCharsSnake))
            ?? 0
        directoryMaxEntries = (try? c.decodeIfPresent(Int.self, forKey: .directoryMaxEntries))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .directoryMaxEntriesSnake))
            ?? 200
        directoryMaxChars = (try? c.decodeIfPresent(Int.self, forKey: .directoryMaxChars))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .directoryMaxCharsSnake))
            ?? 25_000
        currentStoreRevision = (try? c.decodeIfPresent(Int.self, forKey: .currentStoreRevision))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .currentStoreRevisionSnake))
            ?? 0
        pendingSessions = (try? c.decodeIfPresent(Int.self, forKey: .pendingSessions))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .pendingSessionsSnake))
            ?? 0
        pendingOwnerMessages = (try? c.decodeIfPresent(Int.self, forKey: .pendingOwnerMessages))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .pendingOwnerMessagesSnake))
            ?? 0
        workspaceBusy = (try? c.decodeIfPresent(Bool.self, forKey: .workspaceBusy))
            ?? (try? c.decodeIfPresent(Bool.self, forKey: .workspaceBusySnake))
            ?? false
        gate = try? c.decodeIfPresent(MemoryDreamGateDecision.self, forKey: .gate)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(activeMemoryCount, forKey: .activeMemoryCount)
        try c.encode(directoryChars, forKey: .directoryChars)
        try c.encode(directoryMaxEntries, forKey: .directoryMaxEntries)
        try c.encode(directoryMaxChars, forKey: .directoryMaxChars)
        try c.encode(currentStoreRevision, forKey: .currentStoreRevision)
        try c.encode(pendingSessions, forKey: .pendingSessions)
        try c.encode(pendingOwnerMessages, forKey: .pendingOwnerMessages)
        try c.encode(workspaceBusy, forKey: .workspaceBusy)
        try c.encodeIfPresent(gate, forKey: .gate)
    }
}

public struct MemoryDreamRunStats: Codable, Sendable, Equatable {
    public let activeBefore: Int
    public let activeAfter: Int
    public let sessionsScanned: Int
    public let messagesInspected: Int
    public let created: Int
    public let updated: Int
    public let superseded: Int
    public let forgotten: Int
    public let proposed: Int
    public let hasProposedField: Bool
    public let droppedInvalid: Int
    public let droppedUnverified: Int
    public let circuitBroken: Bool

    public init(
        activeBefore: Int = 0,
        activeAfter: Int = 0,
        sessionsScanned: Int = 0,
        messagesInspected: Int = 0,
        created: Int = 0,
        updated: Int = 0,
        superseded: Int = 0,
        forgotten: Int = 0,
        proposed: Int = 0,
        hasProposedField: Bool = true,
        droppedInvalid: Int = 0,
        droppedUnverified: Int = 0,
        circuitBroken: Bool = false
    ) {
        self.activeBefore = activeBefore
        self.activeAfter = activeAfter
        self.sessionsScanned = sessionsScanned
        self.messagesInspected = messagesInspected
        self.created = created
        self.updated = updated
        self.superseded = superseded
        self.forgotten = forgotten
        self.proposed = proposed
        self.hasProposedField = hasProposedField
        self.droppedInvalid = droppedInvalid
        self.droppedUnverified = droppedUnverified
        self.circuitBroken = circuitBroken
    }

    enum CodingKeys: String, CodingKey {
        case activeBefore, activeAfter, sessionsScanned, messagesInspected
        case created, updated, superseded, forgotten, proposed
        case droppedInvalid, droppedUnverified, circuitBroken
        case activeBeforeSnake = "active_before"
        case activeAfterSnake = "active_after"
        case sessionsScannedSnake = "sessions_scanned"
        case messagesInspectedSnake = "messages_inspected"
        case droppedInvalidSnake = "dropped_invalid"
        case droppedUnverifiedSnake = "dropped_unverified"
        case circuitBrokenSnake = "circuit_broken"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        activeBefore = (try? c.decodeIfPresent(Int.self, forKey: .activeBefore))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .activeBeforeSnake)) ?? 0
        activeAfter = (try? c.decodeIfPresent(Int.self, forKey: .activeAfter))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .activeAfterSnake)) ?? 0
        sessionsScanned = (try? c.decodeIfPresent(Int.self, forKey: .sessionsScanned))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .sessionsScannedSnake)) ?? 0
        messagesInspected = (try? c.decodeIfPresent(Int.self, forKey: .messagesInspected))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .messagesInspectedSnake)) ?? 0
        created = (try? c.decodeIfPresent(Int.self, forKey: .created)) ?? 0
        updated = (try? c.decodeIfPresent(Int.self, forKey: .updated)) ?? 0
        superseded = (try? c.decodeIfPresent(Int.self, forKey: .superseded)) ?? 0
        forgotten = (try? c.decodeIfPresent(Int.self, forKey: .forgotten)) ?? 0
        let decodedProposed = try? c.decodeIfPresent(Int.self, forKey: .proposed)
        hasProposedField = decodedProposed != nil
        proposed = decodedProposed ?? 0
        droppedInvalid = (try? c.decodeIfPresent(Int.self, forKey: .droppedInvalid))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .droppedInvalidSnake)) ?? 0
        droppedUnverified = (try? c.decodeIfPresent(Int.self, forKey: .droppedUnverified))
            ?? (try? c.decodeIfPresent(Int.self, forKey: .droppedUnverifiedSnake)) ?? 0
        circuitBroken = (try? c.decodeIfPresent(Bool.self, forKey: .circuitBroken))
            ?? (try? c.decodeIfPresent(Bool.self, forKey: .circuitBrokenSnake)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(activeBefore, forKey: .activeBefore)
        try c.encode(activeAfter, forKey: .activeAfter)
        try c.encode(sessionsScanned, forKey: .sessionsScanned)
        try c.encode(messagesInspected, forKey: .messagesInspected)
        try c.encode(created, forKey: .created)
        try c.encode(updated, forKey: .updated)
        try c.encode(superseded, forKey: .superseded)
        try c.encode(forgotten, forKey: .forgotten)
        if hasProposedField {
            try c.encode(proposed, forKey: .proposed)
        }
        try c.encode(droppedInvalid, forKey: .droppedInvalid)
        try c.encode(droppedUnverified, forKey: .droppedUnverified)
        try c.encode(circuitBroken, forKey: .circuitBroken)
    }
}

public struct MemoryDreamRunRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let workspaceJid: String?
    public let trigger: String
    public let status: MemoryDreamRunStatus
    public let reason: String?
    public let model: String?
    public let startedAt: String?
    public let finishedAt: String?
    public let summary: String?
    public let stats: MemoryDreamRunStats?
    public let undoState: MemoryDreamUndoState
    public let undoneAt: String?
    public let operations: [MemoryDreamPlannedOperation]
    public let droppedOperationsCount: Int
    public let hasMalformedOperations: Bool
    public let hasOperationsField: Bool

    public init(
        id: String,
        workspaceJid: String? = nil,
        trigger: String = "scheduled",
        status: MemoryDreamRunStatus = .noChange,
        reason: String? = nil,
        model: String? = nil,
        startedAt: String? = nil,
        finishedAt: String? = nil,
        summary: String? = nil,
        stats: MemoryDreamRunStats? = nil,
        undoState: MemoryDreamUndoState = .none,
        undoneAt: String? = nil,
        operations: [MemoryDreamPlannedOperation] = [],
        droppedOperationsCount: Int = 0,
        hasMalformedOperations: Bool = false,
        hasOperationsField: Bool = true
    ) {
        self.id = id
        self.workspaceJid = workspaceJid
        self.trigger = trigger
        self.status = status
        self.reason = reason
        self.model = model
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.summary = summary
        self.stats = stats
        self.undoState = undoState
        self.undoneAt = undoneAt
        self.operations = operations
        self.droppedOperationsCount = droppedOperationsCount
        self.hasMalformedOperations = hasMalformedOperations
        self.hasOperationsField = hasOperationsField
    }

    enum CodingKeys: String, CodingKey {
        case id, workspaceJid, trigger, status, reason, model, startedAt, finishedAt, summary, stats, undoState, undoneAt, operations
        case droppedOperationsCount, hasMalformedOperations
        case workspaceJidSnake = "workspace_jid"
        case startedAtSnake = "started_at"
        case finishedAtSnake = "finished_at"
        case undoStateSnake = "undo_state"
        case undoneAtSnake = "undone_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        workspaceJid = (try? c.decodeIfPresent(String.self, forKey: .workspaceJid))
            ?? (try? c.decodeIfPresent(String.self, forKey: .workspaceJidSnake))
        trigger = (try? c.decodeIfPresent(String.self, forKey: .trigger)) ?? "scheduled"
        status = (try? c.decodeIfPresent(MemoryDreamRunStatus.self, forKey: .status)) ?? .unknown
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        startedAt = (try? c.decodeIfPresent(String.self, forKey: .startedAt))
            ?? (try? c.decodeIfPresent(String.self, forKey: .startedAtSnake))
        finishedAt = (try? c.decodeIfPresent(String.self, forKey: .finishedAt))
            ?? (try? c.decodeIfPresent(String.self, forKey: .finishedAtSnake))
        summary = try? c.decodeIfPresent(String.self, forKey: .summary)
        stats = try? c.decodeIfPresent(MemoryDreamRunStats.self, forKey: .stats)
        undoState = (try? c.decodeIfPresent(MemoryDreamUndoState.self, forKey: .undoState))
            ?? (try? c.decodeIfPresent(MemoryDreamUndoState.self, forKey: .undoStateSnake))
            ?? .none
        let storedDropped = max(0, (try? c.decodeIfPresent(Int.self, forKey: .droppedOperationsCount)) ?? 0)
        let storedMalformed = (try? c.decodeIfPresent(Bool.self, forKey: .hasMalformedOperations)) ?? false
        if c.contains(.operations), (try? c.decodeNil(forKey: .operations)) != true {
            hasOperationsField = true
            if let decodedOperations = try? c.decode(ResilientArray<MemoryDreamPlannedOperation>.self, forKey: .operations) {
                operations = decodedOperations.elements
                droppedOperationsCount = max(decodedOperations.droppedCount, storedDropped)
                hasMalformedOperations = storedMalformed
            } else {
                operations = []
                droppedOperationsCount = storedDropped
                hasMalformedOperations = true
            }
        } else {
            hasOperationsField = false
            operations = []
            droppedOperationsCount = storedDropped
            hasMalformedOperations = storedMalformed
        }
        undoneAt = (try? c.decodeIfPresent(String.self, forKey: .undoneAt))
            ?? (try? c.decodeIfPresent(String.self, forKey: .undoneAtSnake))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(workspaceJid, forKey: .workspaceJid)
        try c.encode(trigger, forKey: .trigger)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(startedAt, forKey: .startedAt)
        try c.encodeIfPresent(finishedAt, forKey: .finishedAt)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(stats, forKey: .stats)
        try c.encode(undoState, forKey: .undoState)
        if hasOperationsField && !hasMalformedOperations {
            try c.encode(operations, forKey: .operations)
        }
        if droppedOperationsCount > 0 {
            try c.encode(droppedOperationsCount, forKey: .droppedOperationsCount)
        }
        if hasMalformedOperations {
            try c.encode(true, forKey: .hasMalformedOperations)
        }
        try c.encodeIfPresent(undoneAt, forKey: .undoneAt)
    }
}

/// Read-only status overview returned by `GET /api/memory/workspaces/:workspaceJid/dream`.
public struct WorkspaceMemoryDreamStatus: Codable, Sendable, Equatable {
    public let workspaceJid: String
    public let config: MemoryDreamConfig
    public let state: MemoryDreamStateSnapshot
    public let metrics: MemoryDreamMetrics?
    public let runs: [MemoryDreamRunRecord]

    public init(
        workspaceJid: String,
        config: MemoryDreamConfig = MemoryDreamConfig(),
        state: MemoryDreamStateSnapshot = MemoryDreamStateSnapshot(),
        metrics: MemoryDreamMetrics? = nil,
        runs: [MemoryDreamRunRecord] = []
    ) {
        self.workspaceJid = workspaceJid
        self.config = config
        self.state = state
        self.metrics = metrics
        self.runs = runs
    }

    /// Most recent recorded consolidation run, if any.
    public var latestRun: MemoryDreamRunRecord? { runs.first }

    /// Effective status displayed in overview cards: running lock takes precedence, followed by
    /// `state.lastStatus`, then the latest run's status.
    public var effectiveStatus: MemoryDreamRunStatus? {
        if state.running { return .running }
        return state.lastStatus ?? latestRun?.status
    }

    enum CodingKeys: String, CodingKey {
        case workspaceJid, config, state, metrics, runs
        case workspaceJidSnake = "workspace_jid"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workspaceJid = (try? c.decodeIfPresent(String.self, forKey: .workspaceJid))
            ?? (try? c.decodeIfPresent(String.self, forKey: .workspaceJidSnake))
            ?? ""
        config = (try? c.decodeIfPresent(MemoryDreamConfig.self, forKey: .config)) ?? MemoryDreamConfig()
        state = (try? c.decodeIfPresent(MemoryDreamStateSnapshot.self, forKey: .state)) ?? MemoryDreamStateSnapshot()
        metrics = try? c.decodeIfPresent(MemoryDreamMetrics.self, forKey: .metrics)
        let resilientRuns = try? c.decodeIfPresent(ResilientArray<MemoryDreamRunRecord>.self, forKey: .runs)
        resilientRuns?.logDroppedIfNeeded(context: "GET /api/memory/workspaces/:jid/dream runs")
        runs = resilientRuns?.elements ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(workspaceJid, forKey: .workspaceJid)
        try c.encode(config, forKey: .config)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(metrics, forKey: .metrics)
        try c.encode(runs, forKey: .runs)
    }
}
