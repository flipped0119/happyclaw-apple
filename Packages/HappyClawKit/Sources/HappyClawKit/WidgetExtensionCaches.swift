import Foundation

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

public struct HCWidgetPrivacyGate: Codable, Equatable, Sendable {
    public var activeAccountHash: String
    public var activeSessionTag: String
    public var hidePreview: Bool
    public var fullPreviewLeaseUntilMs: Int64?
    public var minPrivacyEpoch: Int

    public init(activeAccountHash: String = "", activeSessionTag: String = "", hidePreview: Bool = true,
                fullPreviewLeaseUntilMs: Int64? = nil, minPrivacyEpoch: Int = 1) {
        self.activeAccountHash = activeAccountHash
        self.activeSessionTag = activeSessionTag
        self.hidePreview = hidePreview
        self.fullPreviewLeaseUntilMs = fullPreviewLeaseUntilMs
        self.minPrivacyEpoch = minPrivacyEpoch
    }

    public mutating func apply(account: String, tag: String, epoch: Int?, hidden: Bool, lease: Int64?) {
        let server = max(1, epoch ?? 1)
        if tag != activeSessionTag {
            minPrivacyEpoch = server
        } else if hidden && !hidePreview {
            tighten(epoch: server)
        } else {
            minPrivacyEpoch = max(minPrivacyEpoch, server)
        }
        activeAccountHash = account
        activeSessionTag = tag
        hidePreview = hidden
        fullPreviewLeaseUntilMs = hidden ? nil : lease
    }

    public mutating func tighten(epoch: Int = 1) {
        minPrivacyEpoch = max(min(minPrivacyEpoch, Int.max - 1) + 1, epoch)
        hidePreview = true
        fullPreviewLeaseUntilMs = nil
    }

    public func allowsPlaintext(contentRedacted: Bool, accountHash: String?, bindingTag: String?,
                                privacyEpoch: Int, nowMs: Int64) -> Bool {
        !contentRedacted && !hidePreview && !activeAccountHash.isEmpty && !activeSessionTag.isEmpty
            && activeAccountHash == accountHash && activeSessionTag == bindingTag
            && minPrivacyEpoch >= 1 && privacyEpoch >= minPrivacyEpoch
            && (fullPreviewLeaseUntilMs ?? 0) > nowMs
    }
}

public struct HCWidgetPrivacyStore: Sendable {
    public static let shared = Self()
    private let directory: URL?
    public init(directory: URL? = nil) { self.directory = directory }
    private var root: URL? { directory ?? HCSystemSnapshotStore.configured()?.directory }

    public static func currentTimeMs(now: Date = Date()) -> Int64 {
        Int64(now.timeIntervalSince1970 * 1_000)
    }

    public func currentGate() -> HCWidgetPrivacyGate? {
        guard let url = root?.appendingPathComponent("privacy-gate.json"),
              let data = try? HCBoundedFileReader.read(url: url, maxBytes: 4096) else { return nil }
        return try? JSONDecoder().decode(HCWidgetPrivacyGate.self, from: data)
    }

    public func allowsSnapshotPlaintext(_ snapshot: HCSystemSnapshot, nowMs: Int64) -> Bool {
        currentGate()?.allowsPlaintext(
            contentRedacted: snapshot.redactionState != .none || snapshot.redactWhenLocked,
            accountHash: snapshot.accountHash, bindingTag: snapshot.bindingTag,
            privacyEpoch: snapshot.privacyEpoch, nowMs: nowMs
        ) == true
    }

    public func allowsSnapshotPlaintextForRender(_ snapshot: HCSystemSnapshot, entryDate: Date,
                                                  entryIsRedacted: Bool, now: Date = Date()) -> Bool {
        let date = max(now, entryDate)
        return !entryIsRedacted && !snapshot.shouldRedactSensitiveContent(at: date)
            && allowsSnapshotPlaintext(snapshot, nowMs: Self.currentTimeMs(now: date))
    }

    public func write(_ gate: HCWidgetPrivacyGate) {
        guard let root else { return }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent("privacy-gate.json")
            let data = try JSONEncoder().encode(gate)
            #if canImport(UIKit)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
            if gate.hidePreview { removeSnapshot() }
        } catch {
            unlinkAllSensitiveFiles(in: root)
        }
    }

    public func removeSnapshot() {
        if let root { try? FileManager.default.removeItem(at: root.appendingPathComponent(HCSystemSnapshotStore.snapshotFileName)) }
    }

    public func unlinkAllSensitiveFiles(in directory: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: directory.appendingPathComponent("privacy-gate.json"))
        try? fm.removeItem(at: directory.appendingPathComponent(HCSystemSnapshotStore.snapshotFileName))
        for file in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where file.hasPrefix("fleet-avatar-look.") {
            try? fm.removeItem(at: directory.appendingPathComponent(file))
        }
    }
}

public struct HCFleetAvatarLookCache: Sendable {
    public static let shared = Self()
    private func url(_ hash: String) -> URL? {
        guard hash.count == 16, hash.allSatisfy(\.isHexDigit) else { return nil }
        return HCSystemSnapshotStore.configured()?.directory.appendingPathComponent("fleet-avatar-look.\(hash).json")
    }

    public func look(forAccountHash hash: String) -> HCFleetWireAvatarLook? {
        guard let url = url(hash), let data = try? HCBoundedFileReader.read(url: url, maxBytes: 4096) else { return nil }
        return try? JSONDecoder().decode(HCFleetWireAvatarLook.self, from: data)
    }

    public func write(_ look: HCFleetWireAvatarLook, forAccountHash hash: String) {
        guard let url = url(hash), let data = try? JSONEncoder().encode(look), data.count <= 4096 else { return }
        try? data.write(to: url, options: .atomic)
    }
}
