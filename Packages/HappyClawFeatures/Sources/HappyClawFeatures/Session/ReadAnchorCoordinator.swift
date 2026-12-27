import Foundation
import HappyClawCore
import HappyClawKit

/// A remembered reading position for one session.
///
/// `updatedAt` only drives eviction: the oldest writes are dropped once the store grows past
/// `AppStore.lastReadAnchorsLimit`, so a user with hundreds of sessions cannot grow this
/// without bound.
public struct StoredReadAnchor: Codable, Equatable, Sendable {
    public var messageId: String
    public var updatedAt: Date

    public init(messageId: String, updatedAt: Date) {
        self.messageId = messageId
        self.updatedAt = updatedAt
    }
}

@MainActor
enum ReadAnchorCoordinator {
    /// Where the current identity's reading positions live. Session keys are only unique per
    /// server and account, so each identity (server URL + username, see `namespace`) gets its
    /// own entry; signing into another account never lands on positions from the first one.
    static func readAnchorsDefaultsKey(for store: AppStore) -> String {
        store.scopedDefaultsKey(AppStore.lastReadAnchorsDefaultsKey)
    }

    /// Drops the pre-namespacing global store.
    ///
    /// It is discarded rather than migrated: it holds positions from every identity that used
    /// this device, and nothing in a session key says which account wrote it, so handing it to
    /// whichever identity activates first could restore another account's positions. Losing it
    /// costs one landing on the newest message per session.
    static func discardLegacyReadAnchors(in defaults: UserDefaults, baseKey: String? = nil) {
        let resolvedBaseKey = baseKey ?? AppStore.lastReadAnchorsDefaultsKey
        defaults.removeObject(forKey: resolvedBaseKey)
        #if DEBUG
        // UI tests start from a clean slate; anchors left by an earlier run would otherwise
        // decide where the first launch lands.
        if ProcessInfo.processInfo.arguments.contains("--reset-read-anchors") {
            let prefix = resolvedBaseKey + "."
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
                defaults.removeObject(forKey: key)
            }
        }
        #endif
    }

    static func loadLastReadAnchors(from defaults: UserDefaults, key: String) -> [String: StoredReadAnchor] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: StoredReadAnchor].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    /// Minimum age before recording the same position refreshes its eviction timestamp.
    nonisolated static let readAnchorRefreshInterval: TimeInterval = 3600

    /// Pass nil when following the bottom so the next visit lands on the newest message.
    static func rememberReadAnchor(_ messageId: String?, for sessionKey: String, now: Date = Date(), store: AppStore) {
        guard !sessionKey.isEmpty else { return }
        if let messageId {
            if let stored = store.lastReadAnchorBySessionKey[sessionKey], stored.messageId == messageId {
                // Same position again: only refresh the eviction timestamp, and at most hourly,
                // so a session read often but always left at the same place is not evicted
                // first, without a disk write on every scene change.
                guard now.timeIntervalSinceReferenceDate - stored.updatedAt.timeIntervalSinceReferenceDate >= Self.readAnchorRefreshInterval else { return }
            }
            store.lastReadAnchorBySessionKey[sessionKey] = StoredReadAnchor(messageId: messageId, updatedAt: now)
            trimLastReadAnchors(store: store)
        } else {
            guard store.lastReadAnchorBySessionKey[sessionKey] != nil else { return }
            store.lastReadAnchorBySessionKey.removeValue(forKey: sessionKey)
        }
        saveLastReadAnchors(store: store)
        if store.persistsSessionState {
            store.activeEventRouter.enqueueReadAnchorCommit(messageId, for: sessionKey, updatedAt: now)
        }
    }

    /// Where opening `sessionKey` should land, given the messages currently loaded for it.
    static func initialScrollPlacement(for sessionKey: String, store: AppStore) -> HCChatScrollPolicy.InitialPlacement {
        // Validate the anchor against the rows the timeline actually renders, not the raw cache:
        // a queued or steer message is read as a visible optimistic row, then its receipt turns it
        // into a hidden follow-up with the same id. Its id stays in `store.messagesBySessionKey`, so the
        // anchor used to resolve, the list scrolled to a row that does not exist and opened blank.
        let rendered = ActiveMessagesMemo.build(ActiveMessagesMemo.Inputs(
            sessionKey: sessionKey,
            messages: store.messagesBySessionKey[sessionKey] ?? [],
            pending: [],
            queuedFollowUpIds: Set((store.followUpsBySessionKey[sessionKey] ?? []).map(\.id))
        ))
        return HCChatScrollPolicy.resolveInitialPlacement(
            rememberedAnchorId: store.lastReadAnchorBySessionKey[sessionKey]?.messageId,
            loadedMessageIds: Set(rendered.map(\.id))
        )
    }

    static func trimLastReadAnchors(store: AppStore) {
        let limit = AppStore.lastReadAnchorsLimit
        guard store.lastReadAnchorBySessionKey.count > limit else { return }
        let keep = store.lastReadAnchorBySessionKey
            .sorted { $0.value.updatedAt.timeIntervalSinceReferenceDate > $1.value.updatedAt.timeIntervalSinceReferenceDate }
            .prefix(limit)
        var trimmed: [String: StoredReadAnchor] = [:]
        trimmed.reserveCapacity(keep.count)
        for entry in keep { trimmed[entry.key] = entry.value }
        store.lastReadAnchorBySessionKey = trimmed
    }

    static func saveLastReadAnchors(store: AppStore) {
        guard store.persistsReadAnchors else { return }
        guard let data = try? JSONEncoder().encode(store.lastReadAnchorBySessionKey) else { return }
        store.userDefaults.set(data, forKey: readAnchorsDefaultsKey(for: store))
    }

    static func clearLastReadAnchors(store: AppStore) {
        store.lastReadAnchorBySessionKey = [:]
        store.userDefaults.removeObject(forKey: readAnchorsDefaultsKey(for: store))
    }
}
