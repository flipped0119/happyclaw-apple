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

extension AppStore {
    /// Where the current identity's reading positions live. Session keys are only unique per
    /// server and account, so each identity (server URL + username, see `namespace`) gets its
    /// own entry; signing into another account never lands on positions from the first one.
    var readAnchorsDefaultsKey: String { scopedDefaultsKey(Self.lastReadAnchorsDefaultsKey) }

    /// Drops the pre-namespacing global store.
    ///
    /// It is discarded rather than migrated: it holds positions from every identity that used
    /// this device, and nothing in a session key says which account wrote it, so handing it to
    /// whichever identity activates first could restore another account's positions. Losing it
    /// costs one landing on the newest message per session.
    static func discardLegacyReadAnchors(in defaults: UserDefaults) {
        defaults.removeObject(forKey: lastReadAnchorsDefaultsKey)
        #if DEBUG
        // UI tests start from a clean slate; anchors left by an earlier run would otherwise
        // decide where the first launch lands.
        if ProcessInfo.processInfo.arguments.contains("--reset-read-anchors") {
            let prefix = lastReadAnchorsDefaultsKey + "."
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

    /// Records (or clears) where the user was reading in `sessionKey`.
    ///
    /// Pass `nil` when the viewport was following the bottom — that is stored as the *absence*
    /// of an anchor, so the next visit lands on the newest message.
    /// How old a remembered anchor's timestamp must be before re-remembering the same message
    /// refreshes it.
    static let readAnchorRefreshInterval: TimeInterval = 3600

    public func rememberReadAnchor(_ messageId: String?, for sessionKey: String, now: Date = Date()) {
        guard !sessionKey.isEmpty else { return }
        if let messageId {
            if let stored = lastReadAnchorBySessionKey[sessionKey], stored.messageId == messageId {
                // Same position again: only refresh the eviction timestamp, and at most hourly,
                // so a session read often but always left at the same place is not evicted
                // first, without a disk write on every scene change.
                guard now.timeIntervalSince(stored.updatedAt) >= Self.readAnchorRefreshInterval else { return }
            }
            lastReadAnchorBySessionKey[sessionKey] = StoredReadAnchor(messageId: messageId, updatedAt: now)
            trimLastReadAnchors()
        } else {
            guard lastReadAnchorBySessionKey[sessionKey] != nil else { return }
            lastReadAnchorBySessionKey.removeValue(forKey: sessionKey)
        }
        saveLastReadAnchors()
        if persistsSessionState {
            activeEventRouter.enqueueReadAnchorCommit(messageId, for: sessionKey, updatedAt: now)
        }
    }

    /// Where opening `sessionKey` should land, given the messages currently loaded for it.
    public func initialScrollPlacement(for sessionKey: String) -> HCChatScrollPolicy.InitialPlacement {
        // Validate the anchor against the rows the timeline actually renders, not the raw cache:
        // a queued or steer message is read as a visible optimistic row, then its receipt turns it
        // into a hidden follow-up with the same id. Its id stays in `messagesBySessionKey`, so the
        // anchor used to resolve, the list scrolled to a row that does not exist and opened blank.
        let rendered = ActiveMessagesMemo.build(ActiveMessagesMemo.Inputs(
            sessionKey: sessionKey,
            messages: messagesBySessionKey[sessionKey] ?? [],
            pending: [],
            queuedFollowUpIds: Set((followUpsBySessionKey[sessionKey] ?? []).map(\.id))
        ))
        return HCChatScrollPolicy.resolveInitialPlacement(
            rememberedAnchorId: lastReadAnchorBySessionKey[sessionKey]?.messageId,
            loadedMessageIds: Set(rendered.map(\.id))
        )
    }

    func trimLastReadAnchors() {
        let limit = Self.lastReadAnchorsLimit
        guard lastReadAnchorBySessionKey.count > limit else { return }
        let keep = lastReadAnchorBySessionKey
            .sorted { $0.value.updatedAt > $1.value.updatedAt }
            .prefix(limit)
        var trimmed: [String: StoredReadAnchor] = [:]
        trimmed.reserveCapacity(keep.count)
        for entry in keep { trimmed[entry.key] = entry.value }
        lastReadAnchorBySessionKey = trimmed
    }

    func saveLastReadAnchors() {
        guard persistsReadAnchors else { return }
        guard let data = try? JSONEncoder().encode(lastReadAnchorBySessionKey) else { return }
        userDefaults.set(data, forKey: readAnchorsDefaultsKey)
    }

    func clearLastReadAnchors() {
        lastReadAnchorBySessionKey = [:]
        userDefaults.removeObject(forKey: readAnchorsDefaultsKey)
    }
}
