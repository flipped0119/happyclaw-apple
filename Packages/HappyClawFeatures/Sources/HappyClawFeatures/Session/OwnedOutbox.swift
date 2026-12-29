import Foundation
import HappyClawCore
import HappyClawSession

@MainActor
enum OwnedOutbox {
    struct OwnerConflict: Error {}

    struct Header {
        let ownerUserId: String?
    }

    /// Only current-format manifests participate in ownership reconciliation.
    /// Leave unsupported versions and malformed data to the recovery loader.
    static func header(in directory: URL?) throws -> Header? {
        if case let .header(version, owner) = try HCMessageOutboxStore.inspectManifest(in: directory),
           version == HCMessageOutboxStore.currentVersion {
            return Header(ownerUserId: owner)
        }
        return nil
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

    static func load(in directory: URL, owner: String, now: Date) throws -> OutboxLoadReport? {
        switch try HCMessageOutboxStore.inspectManifest(in: directory) {
        case .absent:
            // SQLite-only entries can still reference files in this directory.
            return nil
        case let .header(version, stored) where version == HCMessageOutboxStore.currentVersion && stored != owner:
            throw OwnerConflict()
        default:
            return try HCMessageOutboxStore.loadReport(in: directory, now: now)
        }
    }

    static func save(_ items: [PendingOutgoingMessage], in directory: URL?, owner: String) throws -> Bool {
        if let manifest = try header(in: directory), manifest.ownerUserId != owner {
            throw OwnerConflict()
        }
        return HCMessageOutboxStore.saveSync(items, in: directory, ownerUserId: owner)
    }
}
