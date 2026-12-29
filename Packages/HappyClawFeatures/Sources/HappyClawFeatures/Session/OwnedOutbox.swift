import Foundation
import HappyClawCore
import HappyClawSession

@MainActor
enum OwnedOutbox {
    struct OwnerConflict: Error {}

    struct Header {
        let ownerUserId: String?
    }

    /// Any existing manifest participates in ownership reconciliation.
    /// Unsupported versions or malformed JSON cannot establish ownership and
    /// return an unknown owner so callers quarantine the whole directory intact.
    static func header(in directory: URL?) throws -> Header? {
        switch try HCMessageOutboxStore.inspectManifest(in: directory) {
        case .absent:
            return nil
        case let .header(version, owner) where version == HCMessageOutboxStore.currentVersion:
            return Header(ownerUserId: owner)
        case .header, .corruptOrUnknownFormat:
            return Header(ownerUserId: nil)
        }
    }

    static func quarantine(in directory: URL?) throws {
        try HCMessageOutboxStore.quarantineDirectory(in: directory)
    }

    static func confirmedAbsent(_ directory: URL) -> Bool {
        !HCMessageOutboxStore.hasAnyOutboxOrQuarantine(in: directory)
    }

    @discardableResult
    static func clearVerified(in directory: URL, owner: String?, discardUnreadable: Bool = false) -> Bool {
        do {
            guard let owner, !owner.isEmpty else {
                try quarantine(in: directory)
                return true
            }
            switch try HCMessageOutboxStore.inspectManifest(in: directory) {
            case .absent:
                HCMessageOutboxStore.clear(in: directory)
            case let .header(version, stored) where version == HCMessageOutboxStore.currentVersion && stored == owner:
                HCMessageOutboxStore.clear(in: directory)
            default:
                try quarantine(in: directory)
            }
            return true
        } catch {
            guard discardUnreadable, owner != nil else { return false }
            do {
                try quarantine(in: directory)
                return true
            } catch {
                return false
            }
        }
    }

    static func load(
        in directory: URL,
        owner: String,
        now: Date,
        protectedAttachmentFileKeys: Set<String> = []
    ) throws -> OutboxLoadReport? {
        switch try HCMessageOutboxStore.inspectManifest(in: directory) {
        case .absent:
            // SQLite-only entries can still reference files in this directory.
            return nil
        case let .header(version, stored) where version == HCMessageOutboxStore.currentVersion:
            guard stored == owner else { throw OwnerConflict() }
            let report = try HCMessageOutboxStore.loadReport(
                in: directory,
                now: now,
                protectedAttachmentFileKeys: protectedAttachmentFileKeys
            )
            if report.quarantinedManifest && protectedAttachmentFileKeys.isEmpty {
                try quarantine(in: directory)
            }
            return report
        case .header, .corruptOrUnknownFormat:
            guard protectedAttachmentFileKeys.isEmpty else { throw OwnerConflict() }
            try quarantine(in: directory)
            return OutboxLoadReport(items: [], quarantinedManifest: true, skippedCorruptedCount: 0)
        }
    }

    static func save(_ items: [PendingOutgoingMessage], in directory: URL?, owner: String) throws -> Bool {
        if let manifest = try header(in: directory), manifest.ownerUserId != owner {
            throw OwnerConflict()
        }
        return HCMessageOutboxStore.saveSync(items, in: directory, ownerUserId: owner)
    }
}
