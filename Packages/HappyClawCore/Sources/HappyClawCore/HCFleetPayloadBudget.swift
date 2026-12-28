import Foundation

/// Payload byte-budget enforcement, canonical JSON serialization, and 5-stage progressive
/// trimming for Fleet Live Activity payloads (RFC-0002 §2.5 / §3.2).
public enum HCFleetPayloadBudget {
    /// Hard budget for canonical `content-state` JSON bytes inside an APNs push envelope.
    public static let maxEncodedPayloadBytes = 3_072
    /// Hard budget for combined local `Activity.request` / `update` (`attributes + contentState`).
    public static let maxLocalActivityBytes = 3_584
    /// Hard budget for full APNs JSON envelope (leaving 196 B safety margin below Apple's 4,096 B limit).
    public static let maxAPNsEnvelopeBytes = 3_900
    /// Hard budget for fixed 5-field `HCFleetActivityAttributes` canonical JSON (`privacyEpoch <= 999_999_999`).
    public static let maxAttributesBytes = 160

    /// Encodes a value into canonical compact JSON with sorted keys and unescaped forward slashes,
    /// matching the cross-platform Golden Fixture format byte-for-byte.
    public static func encodeCanonicalJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return try encoder.encode(value)
    }

    public static func encodedByteCount(_ state: HCFleetState) -> Int {
        (try? encodeCanonicalJSON(state).count) ?? Int.max
    }

    /// Validates that local `Activity` attributes + contentState stay within the 3,584-byte local budget.
    public static func validateLocalPayload(attributesJSONBytes: Int, contentState: HCFleetState) -> Bool {
        guard attributesJSONBytes > 0, attributesJSONBytes <= maxAttributesBytes else { return false }
        let stateBytes = encodedByteCount(contentState)
        guard stateBytes <= maxEncodedPayloadBytes else { return false }
        return attributesJSONBytes + stateBytes <= maxLocalActivityBytes
    }

    /// Truncates `text` strictly on Swift `Character` (extended grapheme cluster) boundaries so CJK
    /// characters, combining marks, and ZWJ emoji sequences are never split mid-sequence.
    public static func truncateGraphemeClusters(
        _ text: String,
        maxCharacters: Int,
        maxUTF8Bytes: Int
    ) -> String {
        guard maxCharacters > 0, maxUTF8Bytes > 0 else { return "" }
        if text.count <= maxCharacters && text.utf8.count <= maxUTF8Bytes {
            return text
        }
        var result = ""
        result.reserveCapacity(min(text.utf8.count, maxUTF8Bytes))
        var charCount = 0
        var byteCount = 0
        for ch in text {
            guard charCount < maxCharacters else { break }
            let chBytes = String(ch).utf8.count
            if byteCount + chBytes > maxUTF8Bytes {
                break
            }
            result.append(ch)
            charCount += 1
            byteCount += chBytes
        }
        return result
    }

    /// Applies the RFC-0002 §2.5 5-stage progressive trimming sequence until `content-state`
    /// encodes within `maxBytes` (default `3,072 B`), with minimal count-only fallback:
    /// 1. Drop `detail`
    /// 2. Drop `place` and `workflowPhase`
    /// 3. Shrink `title` (48 B → 24 B → 12 B) and fold `deepLink` to `"happyclaw://pending"`
    /// 4. Shorten item `id` to `"i:<index>"`
    /// 5. Pop trailing items until within budget (or empty items fallback)
    public static func fitContentState(
        _ state: HCFleetState,
        maxBytes: Int = maxEncodedPayloadBytes
    ) -> HCFleetState {
        if encodedByteCount(state) <= maxBytes {
            return state
        }

        // Stage 1: drop `detail`
        var workingItems = state.items.map { item in
            HCFleetItem(
                id: item.id,
                kind: item.kind,
                title: item.title,
                place: item.place,
                detail: nil,
                workflowPhase: item.workflowPhase,
                since: item.since,
                deepLink: item.deepLink,
                isBackground: item.isBackground,
                progress: item.progress
            )
        }
        var candidate = rebuild(state, items: workingItems)
        if encodedByteCount(candidate) <= maxBytes { return candidate }

        // Stage 2: drop `place` and `workflowPhase`
        workingItems = workingItems.map { item in
            HCFleetItem(
                id: item.id,
                kind: item.kind,
                title: item.title,
                place: nil,
                detail: nil,
                workflowPhase: nil,
                since: item.since,
                deepLink: item.deepLink,
                isBackground: item.isBackground,
                progress: item.progress
            )
        }
        candidate = rebuild(state, items: workingItems)
        if encodedByteCount(candidate) <= maxBytes { return candidate }

        // Stage 3: shrink `title` (48 B -> 24 B -> 12 B) and fold `deepLink`
        for titleLimit in [48, 24, 12] {
            workingItems = workingItems.map { item in
                HCFleetItem(
                    id: item.id,
                    kind: item.kind,
                    title: truncateGraphemeClusters(item.title, maxCharacters: titleLimit, maxUTF8Bytes: titleLimit),
                    place: nil,
                    detail: nil,
                    workflowPhase: nil,
                    since: item.since,
                    deepLink: HCFleetItem.fallbackDeepLink,
                    isBackground: item.isBackground,
                    progress: item.progress
                )
            }
            candidate = rebuild(state, items: workingItems)
            if encodedByteCount(candidate) <= maxBytes { return candidate }
        }

        // Stage 4: shorten item IDs to `"i:<index>"`
        workingItems = workingItems.enumerated().map { index, item in
            HCFleetItem(
                id: "i:\(index)",
                kind: item.kind,
                title: item.title,
                place: nil,
                detail: nil,
                workflowPhase: nil,
                since: item.since,
                deepLink: HCFleetItem.fallbackDeepLink,
                isBackground: item.isBackground,
                progress: item.progress
            )
        }
        candidate = rebuild(state, items: workingItems)
        if encodedByteCount(candidate) <= maxBytes { return candidate }

        // Stage 5: pop trailing items until within budget (or empty-items count fallback)
        while !workingItems.isEmpty {
            workingItems.removeLast()
            candidate = rebuild(state, items: workingItems)
            if encodedByteCount(candidate) <= maxBytes {
                return candidate
            }
        }

        // Minimal count-only fallback (also dropping avatarLook if still tight)
        let minimal = HCFleetState(
            v: state.v,
            rev: state.rev,
            eventTs: state.eventTs,
            needsYou: state.needsYou,
            working: state.working,
            failed: state.failed,
            done: state.done,
            redacted: state.redacted,
            items: [],
            avatarLook: nil
        )
        return minimal
    }

    private static func rebuild(_ state: HCFleetState, items: [HCFleetItem]) -> HCFleetState {
        HCFleetState(
            v: state.v,
            rev: state.rev,
            eventTs: state.eventTs,
            needsYou: state.needsYou,
            working: state.working,
            failed: state.failed,
            done: state.done,
            redacted: state.redacted,
            items: items,
            avatarLook: state.avatarLook
        )
    }
}
