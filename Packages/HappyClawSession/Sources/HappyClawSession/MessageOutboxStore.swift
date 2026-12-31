import Foundation
import HappyClawCore
import HappyClawKit

public enum OutboxManifestInspection: Sendable, Equatable {
    case absent
    case header(version: Int, ownerUserId: String?)
    case corruptOrUnknownFormat
}

/// Outcome of loading the persisted Outbox manifest with per-entry fault tolerance.
public struct OutboxLoadReport: Sendable {
    public let items: [PendingOutgoingMessage]
    public let quarantinedManifest: Bool
    public let skippedCorruptedCount: Int
    /// IDs of restored items classified as `.unconfirmed` by `HCOutboxRecoveryPolicy`
    /// (already dispatched before crash/kill without server confirmation; held from blind auto-retry).
    public let unconfirmedIds: Set<String>

    public init(
        items: [PendingOutgoingMessage],
        quarantinedManifest: Bool,
        skippedCorruptedCount: Int,
        unconfirmedIds: Set<String> = []
    ) {
        self.items = items
        self.quarantinedManifest = quarantinedManifest
        self.skippedCorruptedCount = skippedCorruptedCount
        self.unconfirmedIds = unconfirmedIds
    }

    public var hadCorruption: Bool {
        quarantinedManifest || skippedCorruptedCount > 0
    }
}

/// Durable, identity-scoped on-disk Outbox for unconfirmed outgoing chat messages.
///
/// Design invariants:
/// - Persisted *before* launching `POST /api/messages` so an app crash/kill mid-flight
///   preserves the original `clientMessageId` for idempotent replay after restart.
/// - Deleted immediately once the server confirms receipt (steady-state footprint = 0 bytes).
/// - Attachment payloads are staged asynchronously off `@MainActor` into sibling files and
///   read lazily on demand, keeping startup hydration and manifest writes fast and non-blocking.
/// - Outbox directory is marked `isExcludedFromBackup = true` so unsent payloads never bloat iCloud backups.
/// - Manifest schema versions are validated; corrupt manifests or entries with permanently missing
///   attachments are quarantined (`outbox.corrupt-<timestamp>.json`) without deadlocking new sends.
/// - Entries older than HappyClaw's 24h `web_message_dedup` window are never auto-replayed
///   silently after a restart; entries older than 7 days are pruned automatically.
public enum HCMessageOutboxStore {
    public static let currentVersion: Int = 1
    /// Matches HappyClaw server `WEB_MESSAGE_DEDUP_TTL_MS` (24 hours).
    public static let serverDedupWindow: TimeInterval = 24 * 60 * 60
    /// Hard retention ceiling so abandoned failed entries never linger indefinitely.
    public static let retentionTTL: TimeInterval = 7 * 24 * 60 * 60
    /// Per-account cap on persisted pending entries.
    public static let maxEntriesPerIdentity: Int = 50

    private static let maxQuarantineFiles = 3
    private static let ioQueue = DispatchQueue(label: "io.happyclaw.ios.message-outbox", qos: .userInitiated)
    /// Attachment file keys currently staged on disk before their owning manifest write commits.
    /// Accessed exclusively on `ioQueue`.
    private nonisolated(unsafe) static var stagedKeysByDirectory: [String: Set<String>] = [:]
    private static let manifestFilename = "outbox.json"
    private static let attachmentsDirName = "attachments"
    private static let corruptPrefix = "outbox.corrupt-"

    private static func rateLimitMessage(for apiError: HappyClawAPIError) -> String {
        let effective = HappyClawAPIClient.retryDelay(for: apiError, fallback: .zero)
        let seconds = Double(effective.components.seconds) + Double(effective.components.attoseconds) / 1e18
        if seconds > 0 {
            return "请求过于频繁，将在 \(Int(seconds.rounded(.up))) 秒后自动重试。"
        }
        return "请求过于频繁，稍后将自动重试。"
    }

    /// Maps a structured API error code (`session_required`, `DEDUP_CONFLICT`, `TOO_MANY_ATTEMPTS`)
    /// or authoritative HTTP status (`409` dedup conflict without `code` on current server `main`,
    /// `429` rate limit) to clear user-facing guidance without inspecting server error-body prose (R0-4.10).
    public static func failureMessage(for error: Error) -> String {
        guard let apiError = error as? HappyClawAPIError else {
            return error.localizedDescription
        }
        switch apiError.knownCode {
        case .sessionRequired:
            return "请先选择一个对话会话后再发送消息。"
        case .dedupConflict:
            return "该消息编号已与另一条内容冲突，请重新编辑后发送。"
        case .tooManyAttempts:
            return rateLimitMessage(for: apiError)
        default:
            break
        }
        switch apiError {
        case .serverError(status: 409, _, _, _, _):
            // Current server `main` (`src/web.ts` DEDUP_CONFLICT) returns 409 with `{ error }` and no `code`.
            return "该消息编号已与另一条内容冲突，请重新编辑后发送。"
        case .serverError(status: 429, _, _, _, _):
            return rateLimitMessage(for: apiError)
        default:
            return apiError.localizedDescription
        }
    }

    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        enc.dateEncodingStrategy = .deferredToDate
        return enc
    }()

    private static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            if let seconds = try? value.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            // Version 1 originally stored dates as whole-second ISO 8601 strings.
            let text = try value.decode(String.self)
            guard let date = HCISO8601.plain.date(from: text) else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid outbox date")
            }
            return date
        }
        return dec
    }()

    private struct Header: Decodable {
        let version: Int
        let ownerUserId: String?
    }

    public static func inspectManifest(in directory: URL?) throws -> OutboxManifestInspection {
        guard let directory else { return .absent }
        return try ioQueue.sync {
            let data: Data
            do {
                data = try Data(contentsOf: directory.appendingPathComponent(manifestFilename))
            } catch CocoaError.fileReadNoSuchFile {
                return .absent
            }
            guard let header = try? decoder.decode(Header.self, from: data) else { return .corruptOrUnknownFormat }
            return .header(version: header.version, ownerUserId: header.ownerUserId)
        }
    }

    public static func quarantineDirectory(in directory: URL?) throws {
        guard let directory else { return }
        try ioQueue.sync {
            let destination = directory.deletingLastPathComponent()
                .appendingPathComponent("\(directory.lastPathComponent).quarantine-\(UUID().uuidString)")
            do {
                try FileManager.default.moveItem(at: directory, to: destination)
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                // No persisted payload left to isolate.
            }
            stagedKeysByDirectory.removeValue(forKey: directoryKey(directory))
        }
    }

    public static func hasAnyOutboxOrQuarantine(in directory: URL) -> Bool {
        ioQueue.sync {
            do {
                let siblings = try FileManager.default.contentsOfDirectory(atPath: directory.deletingLastPathComponent().path)
                let name = directory.lastPathComponent
                return siblings.contains { $0 == name || $0.hasPrefix(name + ".quarantine-") }
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                return false
            } catch {
                return true
            }
        }
    }

    private struct Manifest: Codable {
        let version: Int
        let ownerUserId: String?
        let items: [PersistedItem]
    }

    private struct PersistedQuote: Codable {
        let id: String
        let chatJid: String
        let sender: String
        let senderName: String
        let content: String
        let timestamp: String
        let isFromMe: Bool

        init(from message: ChatMessage) {
            self.id = message.id
            self.chatJid = message.chatJid
            self.sender = message.sender
            self.senderName = message.senderName
            self.content = message.content
            self.timestamp = message.timestamp
            self.isFromMe = message.isFromMe
        }

        func asChatMessage() -> ChatMessage {
            ChatMessage(
                id: id,
                chatJid: chatJid,
                sender: sender,
                senderName: senderName,
                content: content,
                timestamp: timestamp,
                isFromMe: isFromMe
            )
        }
    }

    private struct PersistedItem: Codable {
        let id: String
        let sessionKey: String
        let content: String
        let attachments: [OutboxAttachmentRef]
        let mode: FollowUpMode
        let timestamp: String
        let createdAt: Date
        let error: String?
        let wasSending: Bool
        let autoRetryCount: Int
        let canAutoRetry: Bool
        let draftText: String?
        let draftUpdatedAt: TimeInterval?
        let quotedReply: PersistedQuote?
        let draftClearedOnPersist: Bool?
        let hasDispatched: Bool?
        let chunkFinishInFlight: Bool?
        let preparedAttachments: [Int: PreparedMessageAttachment]?
    }

    private static func safeFileComponent(_ raw: String) -> String {
        let filtered = String(raw.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return filtered.isEmpty ? "item" : String(filtered.prefix(96))
    }

    private static func directoryKey(_ directory: URL) -> String {
        directory.standardizedFileURL.path
    }

    private static func attachmentFileKey(messageId: String, index: Int, attachmentId: String) -> String {
        "\(safeFileComponent(messageId))_\(index)_\(safeFileComponent(attachmentId)).b64"
    }

    private static func excludeFromBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = url
        try? mutable.setResourceValues(values)
    }

    private static func ensureDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        let parent = directory.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            excludeFromBackup(parent)
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        excludeFromBackup(directory)
    }

    /// Writes attachment payloads off `@MainActor` before the manifest is persisted synchronously.
    /// Registered in `stagedKeysByDirectory` so concurrent manifest writes / orphan GC cannot
    /// delete newly staged files while `enqueueOutgoing` is suspended across `await`.
    public static func stageAttachments(
        for messageId: String,
        attachments: [OutgoingImageAttachment],
        in directory: URL?
    ) async throws -> [OutboxAttachmentRef] {
        guard !attachments.isEmpty else { return [] }
        guard let directory else { return [] }
        return try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    let refs = try writeAttachmentsSync(for: messageId, attachments: attachments, in: directory)
                    let dirKey = directoryKey(directory)
                    for ref in refs {
                        stagedKeysByDirectory[dirKey, default: []].insert(ref.fileKey)
                    }
                    continuation.resume(returning: refs)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Releases staged attachment protection once the owning manifest write completes or aborts.
    public static func releaseStagedAttachments(_ refs: [OutboxAttachmentRef], in directory: URL?) {
        guard !refs.isEmpty, let directory else { return }
        ioQueue.sync {
            let dirKey = directoryKey(directory)
            guard var keys = stagedKeysByDirectory[dirKey] else { return }
            for ref in refs {
                keys.remove(ref.fileKey)
            }
            if keys.isEmpty {
                stagedKeysByDirectory.removeValue(forKey: dirKey)
            } else {
                stagedKeysByDirectory[dirKey] = keys
            }
        }
    }

    /// Reads attachment payloads asynchronously off `@MainActor` right before sending.
    public static func loadAttachments(
        _ refs: [OutboxAttachmentRef],
        in directory: URL?
    ) async throws -> [OutgoingImageAttachment] {
        guard !refs.isEmpty else { return [] }
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        return try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    let loaded = try readAttachmentsSync(refs, in: directory)
                    continuation.resume(returning: loaded)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Synchronous single-message attachment read used only when the user taps Edit on a restored item.
    public static func loadAttachmentsSync(
        _ refs: [OutboxAttachmentRef],
        in directory: URL?
    ) throws -> [OutgoingImageAttachment] {
        guard !refs.isEmpty else { return [] }
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        return try ioQueue.sync {
            try readAttachmentsSync(refs, in: directory)
        }
    }

    /// Convenience loader returning restored messages (metadata-only for attachments; no base64 read on main thread).
    public static func load(in directory: URL?, now: Date = Date()) throws -> [PendingOutgoingMessage] {
        try loadReport(in: directory, now: now).items
    }

    /// Loads persisted pending messages with per-entry fault tolerance:
    /// - Only verifies attachment files exist & are non-empty (does not read base64 payloads on startup).
    /// - Quarantines corrupt/unknown-version manifests to `outbox.corrupt-<timestamp>.json` instead of deadlocking.
    /// - Isolates individual entries whose attachment files are permanently missing while restoring healthy entries.
    public static func loadReport(
        in directory: URL?,
        now: Date = Date(),
        protectedAttachmentFileKeys: Set<String> = []
    ) throws -> OutboxLoadReport {
        guard let directory else {
            return OutboxLoadReport(items: [], quarantinedManifest: false, skippedCorruptedCount: 0)
        }
        return try ioQueue.sync {
            let fm = FileManager.default
            let manifestURL = directory.appendingPathComponent(manifestFilename, isDirectory: false)
            let attachmentsDir = directory.appendingPathComponent(attachmentsDirName, isDirectory: true)
            let dirKey = directoryKey(directory)
            let stagedKeys = stagedKeysByDirectory[dirKey] ?? []
            let data: Data
            do {
                data = try Data(contentsOf: manifestURL)
            } catch CocoaError.fileReadNoSuchFile {
                let protectedFiles = stagedKeys.union(protectedAttachmentFileKeys)
                if protectedFiles.isEmpty {
                    try? fm.removeItem(at: attachmentsDir)
                } else {
                    pruneOrphanAttachments(in: attachmentsDir, keeping: protectedFiles)
                }
                return OutboxLoadReport(items: [], quarantinedManifest: false, skippedCorruptedCount: 0)
            }

            let manifest: Manifest
            do {
                manifest = try decoder.decode(Manifest.self, from: data)
            } catch {
                quarantineManifestData(data, manifestURL: manifestURL, in: directory, now: now, removeManifest: true)
                return OutboxLoadReport(items: [], quarantinedManifest: true, skippedCorruptedCount: 0)
            }

            guard manifest.version == currentVersion else {
                // Keep attachments intact on unknown future versions so temporary downgrades remain recoverable.
                quarantineManifestData(data, manifestURL: manifestURL, in: directory, now: now, removeManifest: true)
                return OutboxLoadReport(items: [], quarantinedManifest: true, skippedCorruptedCount: 0)
            }

            var loaded: [PendingOutgoingMessage] = []
            var unconfirmedIds: Set<String> = []
            var referencedFiles: Set<String> = []
            var needsRewrite = false
            var skippedCorruptedCount = 0
            var backedUpCorruptManifest = false

            for entry in manifest.items {
                if now.timeIntervalSince(entry.createdAt) >= retentionTTL {
                    needsRewrite = true
                    continue
                }

                var entryHasCorruptAttachment = false
                for ref in entry.attachments {
                    let fileURL = attachmentsDir.appendingPathComponent(ref.fileKey, isDirectory: false)
                    guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                          let fileType = attrs[.type] as? FileAttributeType,
                          fileType == .typeRegular,
                          let fileSize = attrs[.size] as? NSNumber,
                          fileSize.int64Value > 0
                    else {
                        entryHasCorruptAttachment = true
                        break
                    }
                }

                if entryHasCorruptAttachment {
                    if !backedUpCorruptManifest {
                        quarantineManifestData(data, manifestURL: manifestURL, in: directory, now: now, removeManifest: false)
                        backedUpCorruptManifest = true
                    }
                    skippedCorruptedCount += 1
                    needsRewrite = true
                    continue
                }

                for ref in entry.attachments {
                    referencedFiles.insert(ref.fileKey)
                }

                let withinDedupWindow = now.timeIntervalSince(entry.createdAt) < serverDedupWindow
                let recovery = HCOutboxRecoveryPolicy.evaluate(
                    wasSending: entry.wasSending,
                    hasDispatched: entry.hasDispatched ?? false,
                    chunkFinishInFlight: entry.chunkFinishInFlight ?? false,
                    previousCanAutoRetry: entry.canAutoRetry,
                    previousError: entry.error,
                    withinDedupWindow: withinDedupWindow
                )
                if recovery.state == .unconfirmed {
                    unconfirmedIds.insert(entry.id)
                }

                loaded.append(
                    PendingOutgoingMessage(
                        id: entry.id,
                        sessionKey: entry.sessionKey,
                        content: entry.content,
                        attachments: [],
                        persistedAttachmentRefs: entry.attachments,
                        mode: entry.mode,
                        timestamp: entry.timestamp,
                        createdAt: entry.createdAt,
                        error: recovery.restoredError,
                        isSending: false,
                        autoRetryCount: 0,
                        canAutoRetry: recovery.canAutoRetry,
                        isWaitingAutoRetry: false,
                        hasDispatched: entry.hasDispatched ?? false,
                        quotedReply: entry.quotedReply?.asChatMessage(),
                        draftText: entry.draftText,
                        draftUpdatedAt: entry.draftUpdatedAt,
                        originWindow: nil,
                        draftClearedOnPersist: entry.draftClearedOnPersist ?? false,
                        chunkFinishInFlight: entry.chunkFinishInFlight ?? false,
                        preparedAttachments: entry.preparedAttachments
                    )
                )
            }

            if loaded.count > maxEntriesPerIdentity {
                loaded.sort { ($0.createdAt, $0.timestamp, $0.id) < ($1.createdAt, $1.timestamp, $1.id) }
                loaded = Array(loaded.suffix(maxEntriesPerIdentity))
                let survivingIds = Set(loaded.map(\.id))
                unconfirmedIds.formIntersection(survivingIds)
                referencedFiles = Set(loaded.flatMap { $0.persistedAttachmentRefs.map(\.fileKey) })
                needsRewrite = true
            }

            let protectedFiles = referencedFiles.union(stagedKeys).union(protectedAttachmentFileKeys)
            if loaded.isEmpty {
                try? fm.removeItem(at: manifestURL)
                if protectedFiles.isEmpty {
                    try? fm.removeItem(at: attachmentsDir)
                } else {
                    pruneOrphanAttachments(in: attachmentsDir, keeping: protectedFiles)
                }
            } else if needsRewrite {
                try? writeManifestSync(
                    loaded,
                    in: directory,
                    ownerUserId: manifest.ownerUserId,
                    protectedAttachmentFileKeys: protectedAttachmentFileKeys
                )
            } else {
                pruneOrphanAttachments(in: attachmentsDir, keeping: protectedFiles)
            }

            return OutboxLoadReport(
                items: loaded,
                quarantinedManifest: false,
                skippedCorruptedCount: skippedCorruptedCount,
                unconfirmedIds: unconfirmedIds
            )
        }
    }

    /// Synchronously persists the small manifest so an immediate crash or termination
    /// after launching a network request never loses the `clientMessageId`.
    /// When attachments were staged via `stageAttachments`, this performs zero image I/O.
    @discardableResult
    public static func saveSync(_ items: [PendingOutgoingMessage], in directory: URL?, ownerUserId: String? = nil) -> Bool {
        guard let directory, items.count <= maxEntriesPerIdentity else { return false }
        return ioQueue.sync {
            do {
                try writeManifestSync(items, in: directory, ownerUserId: ownerUserId)
                return true
            } catch {
                return false
            }
        }
    }

    /// Removes all persisted outbox files (including quarantine backups) for an identity.
    public static func clear(in directory: URL?) {
        guard let directory else { return }
        ioQueue.sync {
            let fm = FileManager.default
            stagedKeysByDirectory.removeValue(forKey: directoryKey(directory))
            let manifestURL = directory.appendingPathComponent(manifestFilename, isDirectory: false)
            let attachmentsDir = directory.appendingPathComponent(attachmentsDirName, isDirectory: true)
            try? fm.removeItem(at: manifestURL)
            try? fm.removeItem(at: attachmentsDir)
            if let entries = try? fm.contentsOfDirectory(atPath: directory.path) {
                for name in entries where name.hasPrefix(corruptPrefix) {
                    try? fm.removeItem(at: directory.appendingPathComponent(name, isDirectory: false))
                }
            }
            if let remaining = try? fm.contentsOfDirectory(atPath: directory.path), remaining.isEmpty {
                try? fm.removeItem(at: directory)
            }
        }
    }

    private static func writeAttachmentsSync(
        for messageId: String,
        attachments: [OutgoingImageAttachment],
        in directory: URL
    ) throws -> [OutboxAttachmentRef] {
        let fm = FileManager.default
        let attachmentsDir = directory.appendingPathComponent(attachmentsDirName, isDirectory: true)
        try ensureDirectory(directory)
        try fm.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
        excludeFromBackup(attachmentsDir)

        var refs: [OutboxAttachmentRef] = []
        refs.reserveCapacity(attachments.count)
        for (index, att) in attachments.enumerated() {
            let fileKey = attachmentFileKey(messageId: messageId, index: index, attachmentId: att.id)
            let fileURL = attachmentsDir.appendingPathComponent(fileKey, isDirectory: false)
            if !fm.fileExists(atPath: fileURL.path) {
                try Data(att.data.utf8).write(to: fileURL, options: .atomic)
                excludeFromBackup(fileURL)
            }
            refs.append(
                OutboxAttachmentRef(
                    id: att.id,
                    type: att.type,
                    mimeType: att.mimeType,
                    fileName: att.fileName,
                    fileKey: fileKey
                )
            )
        }
        return refs
    }

    private static func readAttachmentsSync(
        _ refs: [OutboxAttachmentRef],
        in directory: URL
    ) throws -> [OutgoingImageAttachment] {
        let attachmentsDir = directory.appendingPathComponent(attachmentsDirName, isDirectory: true)
        var loaded: [OutgoingImageAttachment] = []
        loaded.reserveCapacity(refs.count)
        for ref in refs {
            let fileURL = attachmentsDir.appendingPathComponent(ref.fileKey, isDirectory: false)
            let b64 = try String(contentsOf: fileURL, encoding: .utf8)
            guard !b64.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            loaded.append(
                OutgoingImageAttachment(
                    id: ref.id,
                    type: ref.type,
                    data: b64,
                    mimeType: ref.mimeType,
                    fileName: ref.fileName
                )
            )
        }
        return loaded
    }

    private static func writeManifestSync(
        _ items: [PendingOutgoingMessage],
        in directory: URL,
        ownerUserId: String?,
        protectedAttachmentFileKeys: Set<String> = []
    ) throws {
        let fm = FileManager.default
        let dirKey = directoryKey(directory)
        let manifestURL = directory.appendingPathComponent(manifestFilename, isDirectory: false)
        let attachmentsDir = directory.appendingPathComponent(attachmentsDirName, isDirectory: true)

        guard !items.isEmpty else {
            if fm.fileExists(atPath: manifestURL.path) { try fm.removeItem(at: manifestURL) }
            let protectedFiles = (stagedKeysByDirectory[dirKey] ?? []).union(protectedAttachmentFileKeys)
            if protectedFiles.isEmpty {
                try? fm.removeItem(at: attachmentsDir)
            } else {
                pruneOrphanAttachments(in: attachmentsDir, keeping: protectedFiles)
            }
            return
        }

        let ordered = items.sorted { ($0.createdAt, $0.timestamp, $0.id) < ($1.createdAt, $1.timestamp, $1.id) }
        try ensureDirectory(directory)

        var persistedItems: [PersistedItem] = []
        persistedItems.reserveCapacity(ordered.count)
        var referencedFiles: Set<String> = []

        for item in ordered {
            let refs: [OutboxAttachmentRef]
            if !item.persistedAttachmentRefs.isEmpty {
                refs = item.persistedAttachmentRefs
            } else if !item.attachments.isEmpty {
                refs = try writeAttachmentsSync(for: item.id, attachments: item.attachments, in: directory)
            } else {
                refs = []
            }
            for ref in refs {
                referencedFiles.insert(ref.fileKey)
            }

            persistedItems.append(
                PersistedItem(
                    id: item.id,
                    sessionKey: item.sessionKey,
                    content: item.content,
                    attachments: refs,
                    mode: item.mode,
                    timestamp: item.timestamp,
                    createdAt: item.createdAt,
                    error: item.error,
                    wasSending: item.isSending,
                    autoRetryCount: item.autoRetryCount,
                    canAutoRetry: item.canAutoRetry,
                    draftText: item.draftText,
                    draftUpdatedAt: item.draftUpdatedAt,
                    quotedReply: item.quotedReply.map(PersistedQuote.init(from:)),
                    draftClearedOnPersist: item.draftClearedOnPersist ? true : nil,
                    hasDispatched: item.hasDispatched ? true : nil,
                    chunkFinishInFlight: item.chunkFinishInFlight ? true : nil,
                    preparedAttachments: item.preparedAttachments
                )
            )
        }

        let manifest = Manifest(version: currentVersion, ownerUserId: ownerUserId, items: persistedItems)
        let encoded = try encoder.encode(manifest)
        if (try? Data(contentsOf: manifestURL)) != encoded {
            try encoded.write(to: manifestURL, options: .atomic)
            excludeFromBackup(manifestURL)
        }

        // The previous manifest owns its files until the atomic replacement succeeds.
        // Committed keys are no longer pending-stage; preserve any other concurrently staged keys.
        if var staged = stagedKeysByDirectory[dirKey] {
            staged.subtract(referencedFiles)
            if staged.isEmpty {
                stagedKeysByDirectory.removeValue(forKey: dirKey)
            } else {
                stagedKeysByDirectory[dirKey] = staged
            }
        }
        let protectedFiles = referencedFiles
            .union(stagedKeysByDirectory[dirKey] ?? [])
            .union(protectedAttachmentFileKeys)
        if protectedFiles.isEmpty {
            try? fm.removeItem(at: attachmentsDir)
        } else {
            pruneOrphanAttachments(in: attachmentsDir, keeping: protectedFiles)
        }
    }

    private static func quarantineManifestData(
        _ data: Data,
        manifestURL: URL,
        in directory: URL,
        now: Date,
        removeManifest: Bool
    ) {
        let fm = FileManager.default
        let millis = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let backupURL = directory.appendingPathComponent("\(corruptPrefix)\(millis)-\(suffix).json", isDirectory: false)
        try? data.write(to: backupURL, options: .atomic)
        excludeFromBackup(backupURL)
        if removeManifest {
            try? fm.removeItem(at: manifestURL)
        }
        pruneOldQuarantineFiles(in: directory)
    }

    private static func pruneOldQuarantineFiles(in directory: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let backups = entries.filter { $0.hasPrefix(corruptPrefix) && $0.hasSuffix(".json") }.sorted()
        guard backups.count > maxQuarantineFiles else { return }
        for stale in backups.prefix(backups.count - maxQuarantineFiles) {
            try? fm.removeItem(at: directory.appendingPathComponent(stale, isDirectory: false))
        }
    }

    private static func pruneOrphanAttachments(in attachmentsDir: URL, keeping referencedFiles: Set<String>) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: attachmentsDir.path) else { return }
        for name in entries where !referencedFiles.contains(name) {
            try? fm.removeItem(at: attachmentsDir.appendingPathComponent(name, isDirectory: false))
        }
    }
}
