import Foundation
import os

// MARK: - Single-FD Bounded File Reader (RFC-0002 §4.1 / §2.5)

public enum HCBoundedFileReadError: Error, Equatable, Sendable {
    case fileTooLarge(limit: Int)
    case unreadableFile
}

/// Reads a file from a single opened `FileHandle` in bounded chunks, handling short reads until EOF
/// or `maxBytes + 1` bytes have been observed (preventing TOCTOU size inflation across processes).
public enum HCBoundedFileReader {
    public static func read(url: URL, maxBytes: Int, chunkSize: Int = 8_192) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let hardCap = max(0, maxBytes) + 1
        var buffer = Data()
        buffer.reserveCapacity(min(hardCap, 16_384))

        while buffer.count < hardCap {
            let remaining = hardCap - buffer.count
            let toRead = min(max(1, chunkSize), remaining)
            guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                break
            }
            buffer.append(chunk)
        }
        if buffer.count > maxBytes {
            throw HCBoundedFileReadError.fileTooLarge(limit: maxBytes)
        }
        return buffer
    }
}

// MARK: - Stat Fingerprint (POSIX stat re-exported via Foundation on Darwin)

private struct HCFileStatFingerprint: Equatable, Sendable {
    let dev: Int32
    let ino: UInt64
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64

    static func probe(url: URL) -> HCFileStatFingerprint? {
        var st = stat()
        let result = url.path.withCString { cPath in
            stat(cPath, &st)
        }
        guard result == 0 else { return nil }
        return HCFileStatFingerprint(
            dev: st.st_dev,
            ino: st.st_ino,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size
        )
    }
}

// MARK: - Local Privacy Gate Model (RFC-0002 §2.5 / §4.1)

/// Persisted App Group privacy gate (`privacy-gate.json`, hard budget 4 KiB = 4,096 B).
/// Missing, unreadable, oversized, expired, or clock-rolled-back gates ALWAYS fail closed.
public struct HCFleetLocalPrivacyGate: Codable, Equatable, Sendable {
    public static let fileName = "privacy-gate.json"
    public static let maxFileBytes = 4_096
    public static let maxRevokedFleetInstanceIds = 128
    public static let minPrivacyEpoch = 1
    public static let maxPrivacyEpoch = 999_999_999

    public let accountHash: String
    public let bindingTag: String
    public let privacyGeneration: Int
    public let minAllowedPrivacyEpoch: Int
    public let redacted: Bool
    public let allowedFleetInstanceIds: [String]
    public let revokedFleetInstanceIds: [String]
    public let leaseExpiresAtMs: Int64
    public let updatedAtMs: Int64

    public init(
        accountHash: String,
        bindingTag: String,
        privacyGeneration: Int,
        minAllowedPrivacyEpoch: Int = 1,
        redacted: Bool = true,
        allowedFleetInstanceIds: [String] = [],
        revokedFleetInstanceIds: [String] = [],
        leaseExpiresAtMs: Int64 = 0,
        updatedAtMs: Int64 = 0
    ) {
        self.accountHash = accountHash
        self.bindingTag = bindingTag
        self.privacyGeneration = max(0, privacyGeneration)
        self.minAllowedPrivacyEpoch = min(max(minAllowedPrivacyEpoch, Self.minPrivacyEpoch), Self.maxPrivacyEpoch)
        self.redacted = redacted
        self.allowedFleetInstanceIds = Self.deduplicatedPreservingOrder(allowedFleetInstanceIds)
        self.revokedFleetInstanceIds = Self.boundedRevokedList(revokedFleetInstanceIds)
        self.leaseExpiresAtMs = leaseExpiresAtMs
        self.updatedAtMs = updatedAtMs
    }

    enum CodingKeys: String, CodingKey {
        case accountHash
        case bindingTag
        case privacyGeneration
        case minAllowedPrivacyEpoch
        case redacted
        case allowedFleetInstanceIds
        case revokedFleetInstanceIds
        case leaseExpiresAtMs
        case updatedAtMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let accountHash = try c.decode(String.self, forKey: .accountHash)
        let bindingTag = try c.decode(String.self, forKey: .bindingTag)
        let privacyGeneration = try c.decode(Int.self, forKey: .privacyGeneration)
        let minEpoch = try c.decode(Int.self, forKey: .minAllowedPrivacyEpoch)
        guard minEpoch >= Self.minPrivacyEpoch, minEpoch <= Self.maxPrivacyEpoch else {
            throw DecodingError.dataCorruptedError(
                forKey: .minAllowedPrivacyEpoch,
                in: c,
                debugDescription: "minAllowedPrivacyEpoch out of bounds"
            )
        }
        // Fail closed when `redacted` is missing or non-boolean.
        let redacted = (try? c.decode(Bool.self, forKey: .redacted)) ?? true
        let allowed = (try? c.decodeIfPresent([String].self, forKey: .allowedFleetInstanceIds)) ?? []
        let revoked = (try? c.decodeIfPresent([String].self, forKey: .revokedFleetInstanceIds)) ?? []
        let leaseExpiresAtMs = try c.decode(Int64.self, forKey: .leaseExpiresAtMs)
        let updatedAtMs = try c.decode(Int64.self, forKey: .updatedAtMs)
        self.init(
            accountHash: accountHash,
            bindingTag: bindingTag,
            privacyGeneration: privacyGeneration,
            minAllowedPrivacyEpoch: minEpoch,
            redacted: redacted,
            allowedFleetInstanceIds: allowed,
            revokedFleetInstanceIds: revoked,
            leaseExpiresAtMs: leaseExpiresAtMs,
            updatedAtMs: updatedAtMs
        )
    }

    /// Merges newly revoked instance IDs preserving insertion order and FIFO-evicting the oldest
    /// entries once the cap (`128`) is exceeded.
    public static func boundedRevokedList(_ ids: [String]) -> [String] {
        let unique = deduplicatedPreservingOrder(ids)
        guard unique.count > maxRevokedFleetInstanceIds else { return unique }
        return Array(unique.suffix(maxRevokedFleetInstanceIds))
    }

    /// Appends additional revoked IDs onto an existing list with FIFO eviction at 128 entries.
    public static func appendingRevoked(_ existing: [String], adding newIds: [String]) -> [String] {
        var ordered = deduplicatedPreservingOrder(existing)
        var seen = Set(ordered)
        for raw in newIds {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            ordered.append(trimmed)
        }
        guard ordered.count > maxRevokedFleetInstanceIds else { return ordered }
        return Array(ordered.suffix(maxRevokedFleetInstanceIds))
    }

    private static func deduplicatedPreservingOrder(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(ids.count)
        for raw in ids {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// Evaluates whether the plaintext lease is currently valid at `nowMs`, rejecting wall-clock rollback.
    public func isLeaseActive(atMs nowMs: Int64) -> Bool {
        nowMs >= updatedAtMs && nowMs < leaseExpiresAtMs
    }

    /// Full 7-point privacy gate check required before rendering plaintext Live Activity UI (RFC-0002 §2.5).
    public func allowsLiveActivityPlaintext(
        contentRedacted: Bool,
        accountHash: String,
        bindingTag: String,
        fleetInstanceId: String,
        privacyEpoch: Int,
        nowMs: Int64
    ) -> Bool {
        guard !contentRedacted else { return false }
        guard !redacted else { return false }
        guard isLeaseActive(atMs: nowMs) else { return false }
        guard !self.accountHash.isEmpty, self.accountHash == accountHash else { return false }
        guard !self.bindingTag.isEmpty, self.bindingTag == bindingTag else { return false }
        guard privacyEpoch >= minAllowedPrivacyEpoch,
              privacyEpoch >= Self.minPrivacyEpoch,
              privacyEpoch <= Self.maxPrivacyEpoch else { return false }
        guard !fleetInstanceId.isEmpty,
              !revokedFleetInstanceIds.contains(fleetInstanceId),
              allowedFleetInstanceIds.contains(fleetInstanceId) else { return false }
        return true
    }

    /// Full 5-point privacy gate check required before rendering plaintext Widget / EntityQuery data (RFC-0002 §4.1).
    public func allowsSnapshotPlaintext(
        _ snapshot: HCSystemSnapshot,
        nowMs: Int64
    ) -> Bool {
        guard !redacted else { return false }
        guard isLeaseActive(atMs: nowMs) else { return false }
        guard let snapAccount = snapshot.accountHash, !snapAccount.isEmpty, snapAccount == accountHash else {
            return false
        }
        guard let snapBinding = snapshot.bindingTag, !snapBinding.isEmpty, snapBinding == bindingTag else {
            return false
        }
        guard snapshot.privacyGeneration == privacyGeneration,
              snapshot.redactionState == .none,
              !snapshot.redactWhenLocked else {
            return false
        }
        return true
    }
}

// MARK: - HCFleetLocalPrivacyGateCache (RFC-0002 §2.5 / §3.1 / §4.1)

/// Lightweight cross-process privacy gate cache backed by `OSAllocatedUnfairLock`.
/// Every lookup performs a microsecond `stat` check to detect updates or unlinks from the host app,
/// and reads at most `4,096 B` from a single file descriptor (failing closed on any error).
public final class HCFleetLocalPrivacyGateCache: Sendable {
    private struct Entry: Sendable {
        var fingerprint: HCFileStatFingerprint?
        var gate: HCFleetLocalPrivacyGate?
    }

    public static let shared = HCFleetLocalPrivacyGateCache()

    private let directoryOverride: URL?
    private let state = OSAllocatedUnfairLock<Entry>(initialState: Entry())

    public init(directory: URL? = nil) {
        self.directoryOverride = directory
    }

    public static func currentTimeMs(now: Date = Date()) -> Int64 {
        Int64(now.timeIntervalSince1970 * 1_000)
    }

    public func resolvedDirectory() -> URL? {
        directoryOverride ?? HCSystemSnapshotStore.configured()?.directory
    }

    public func gateFileURL() -> URL? {
        resolvedDirectory()?.appendingPathComponent(HCFleetLocalPrivacyGate.fileName, isDirectory: false)
    }

    /// Reads the latest `privacy-gate.json` using `stat`-based cache validation and bounded 4 KiB read.
    /// Returns `nil` (fail-closed) when missing, oversized, corrupted, or unreadable.
    public func currentGate() -> HCFleetLocalPrivacyGate? {
        guard let url = gateFileURL() else {
            state.withLock { $0 = Entry() }
            return nil
        }
        guard let fingerprint = HCFileStatFingerprint.probe(url: url) else {
            state.withLock { $0 = Entry() }
            return nil
        }
        if let cached = state.withLock({ entry -> HCFleetLocalPrivacyGate? in
            guard entry.fingerprint == fingerprint else { return nil }
            return entry.gate
        }) {
            return cached
        }
        guard fingerprint.size <= Int64(HCFleetLocalPrivacyGate.maxFileBytes),
              let data = try? HCBoundedFileReader.read(url: url, maxBytes: HCFleetLocalPrivacyGate.maxFileBytes),
              let decoded = try? JSONDecoder().decode(HCFleetLocalPrivacyGate.self, from: data) else {
            state.withLock { $0 = Entry(fingerprint: nil, gate: nil) }
            return nil
        }
        state.withLock { $0 = Entry(fingerprint: fingerprint, gate: decoded) }
        return decoded
    }

    public func invalidateMemoryCache() {
        state.withLock { $0 = Entry() }
    }

    /// Full 7-point Live Activity privacy check (fail-closed if gate is absent or unreadable).
    public func allowsLiveActivityPlaintext(
        contentRedacted: Bool,
        accountHash: String,
        bindingTag: String,
        fleetInstanceId: String,
        privacyEpoch: Int,
        nowMs: Int64 = HCFleetLocalPrivacyGateCache.currentTimeMs()
    ) -> Bool {
        guard let gate = currentGate() else { return false }
        return gate.allowsLiveActivityPlaintext(
            contentRedacted: contentRedacted,
            accountHash: accountHash,
            bindingTag: bindingTag,
            fleetInstanceId: fleetInstanceId,
            privacyEpoch: privacyEpoch,
            nowMs: nowMs
        )
    }

    /// Full 5-point Widget / EntityQuery snapshot privacy check (fail-closed if gate is absent or unreadable).
    public func allowsSnapshotPlaintext(
        _ snapshot: HCSystemSnapshot,
        nowMs: Int64 = HCFleetLocalPrivacyGateCache.currentTimeMs()
    ) -> Bool {
        guard let gate = currentGate() else { return false }
        return gate.allowsSnapshotPlaintext(snapshot, nowMs: nowMs)
    }

    /// Render-time secondary privacy check for Widget `View.body` (RFC-0002 §4.1).
    /// Always checks the live wall clock `now` (preserving wall-clock rollback defense `nowMs >= updatedAtMs`
    /// and current lease expiry `nowMs < leaseExpiresAtMs`), and only evaluates `entryDate` when
    /// `entryDate > now` (future pre-rendered timeline entries). Never falsely redacts a live entry
    /// simply because `privacy-gate.json` was refreshed (`updatedAtMs`) after `entryDate`.
    public func allowsSnapshotPlaintextForRender(
        _ snapshot: HCSystemSnapshot,
        entryDate: Date,
        entryIsRedacted: Bool,
        now: Date = Date()
    ) -> Bool {
        guard !entryIsRedacted else { return false }
        let nowMs = Self.currentTimeMs(now: now)
        guard allowsSnapshotPlaintext(snapshot, nowMs: nowMs),
              !snapshot.shouldRedactSensitiveContent(at: now) else {
            return false
        }
        if entryDate.timeIntervalSinceReferenceDate > now.timeIntervalSinceReferenceDate {
            let entryMs = Self.currentTimeMs(now: entryDate)
            guard allowsSnapshotPlaintext(snapshot, nowMs: entryMs),
                  !snapshot.shouldRedactSensitiveContent(at: entryDate) else {
                return false
            }
        }
        return true
    }

    /// Atomically persists `privacy-gate.json`, enforcing the 4 KiB budget.
    /// On write failure (e.g. ENOSPC), callers should invoke `unlinkAllSensitiveFiles(in:)` so
    /// extensions immediately fail closed instead of reading a stale plaintext file.
    public func write(_ gate: HCFleetLocalPrivacyGate, to directory: URL? = nil) throws {
        guard let dir = directory ?? resolvedDirectory() else {
            throw HCBoundedFileReadError.unreadableFile
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(gate)
        guard data.count <= HCFleetLocalPrivacyGate.maxFileBytes else {
            throw HCBoundedFileReadError.fileTooLarge(limit: HCFleetLocalPrivacyGate.maxFileBytes)
        }
        let url = dir.appendingPathComponent(HCFleetLocalPrivacyGate.fileName, isDirectory: false)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #if canImport(UIKit)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        invalidateMemoryCache()
    }

    /// Fail-closed fallback used when tightening privacy or signing out and disk writes fail (e.g. ENOSPC):
    /// sequentially unlinks `privacy-gate.json`, `system-snapshot.json`, and `fleet-avatar-look.*.json`.
    public func unlinkAllSensitiveFiles(in directory: URL? = nil) {
        defer { invalidateMemoryCache() }
        guard let dir = directory ?? resolvedDirectory() else { return }
        let fm = FileManager.default
        let gateURL = dir.appendingPathComponent(HCFleetLocalPrivacyGate.fileName, isDirectory: false)
        let snapshotURL = dir.appendingPathComponent(HCSystemSnapshotStore.snapshotFileName, isDirectory: false)
        _ = gateURL.path.withCString { unlink($0) }
        _ = snapshotURL.path.withCString { unlink($0) }
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for item in items where item.lastPathComponent.hasPrefix("fleet-avatar-look.") && item.pathExtension == "json" {
                _ = item.path.withCString { unlink($0) }
            }
        }
    }
}

// MARK: - HCFleetAvatarLookCache (RFC-0002 §3.1)

/// Lightweight `stat`-validated cache for per-account `fleet-avatar-look.<accountHash>.json` (≤ 4 KiB).
public final class HCFleetAvatarLookCache: Sendable {
    public static let maxFileBytes = 4_096

    private struct CachedLook: Sendable {
        let fingerprint: HCFileStatFingerprint
        let look: HCFleetWireAvatarLook
    }

    public static let shared = HCFleetAvatarLookCache()

    private let directoryOverride: URL?
    private let cache = OSAllocatedUnfairLock<[String: CachedLook]>(initialState: [:])

    public init(directory: URL? = nil) {
        self.directoryOverride = directory
    }

    public static func fileName(forAccountHash accountHash: String) -> String? {
        guard isSafeHexIdentifier(accountHash) else { return nil }
        return "fleet-avatar-look.\(accountHash).json"
    }

    private static func isSafeHexIdentifier(_ value: String) -> Bool {
        guard value.utf8.count >= 8, value.utf8.count <= 64 else { return false }
        return value.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
        }
    }

    private func resolvedDirectory() -> URL? {
        directoryOverride ?? HCSystemSnapshotStore.configured()?.directory
    }

    public func look(forAccountHash accountHash: String) -> HCFleetWireAvatarLook? {
        guard let dir = resolvedDirectory(),
              let name = Self.fileName(forAccountHash: accountHash) else {
            return nil
        }
        let url = dir.appendingPathComponent(name, isDirectory: false)
        guard let fingerprint = HCFileStatFingerprint.probe(url: url) else {
            _ = cache.withLock { $0.removeValue(forKey: accountHash) }
            return nil
        }
        if let hit = cache.withLock({ map -> HCFleetWireAvatarLook? in
            guard let existing = map[accountHash], existing.fingerprint == fingerprint else { return nil }
            return existing.look
        }) {
            return hit
        }
        guard fingerprint.size <= Int64(Self.maxFileBytes),
              let data = try? HCBoundedFileReader.read(url: url, maxBytes: Self.maxFileBytes),
              let decoded = try? JSONDecoder().decode(HCFleetWireAvatarLook.self, from: data) else {
            _ = cache.withLock { $0.removeValue(forKey: accountHash) }
            return nil
        }
        cache.withLock { $0[accountHash] = CachedLook(fingerprint: fingerprint, look: decoded) }
        return decoded
    }

    public func write(_ look: HCFleetWireAvatarLook, forAccountHash accountHash: String, to directory: URL? = nil) throws {
        guard let dir = directory ?? resolvedDirectory(),
              let name = Self.fileName(forAccountHash: accountHash) else {
            throw HCBoundedFileReadError.unreadableFile
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(look)
        guard data.count <= Self.maxFileBytes else {
            throw HCBoundedFileReadError.fileTooLarge(limit: Self.maxFileBytes)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name, isDirectory: false)
        #if canImport(UIKit)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        _ = cache.withLock { $0.removeValue(forKey: accountHash) }
    }

    public func remove(forAccountHash accountHash: String, in directory: URL? = nil) {
        _ = cache.withLock { $0.removeValue(forKey: accountHash) }
        guard let dir = directory ?? resolvedDirectory(),
              let name = Self.fileName(forAccountHash: accountHash) else { return }
        let url = dir.appendingPathComponent(name, isDirectory: false)
        _ = url.path.withCString { unlink($0) }
    }

    public func invalidateMemoryCache() {
        cache.withLock { $0.removeAll() }
    }
}
