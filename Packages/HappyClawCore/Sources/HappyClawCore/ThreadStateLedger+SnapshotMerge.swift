import HappyClawKit

extension ThreadStateLedger {
    /// Each retained row goes before its first surviving successor in the previous
    /// timeline. When several identities match that successor, the leftmost wins.
    static func mergeHeld(_ held: Set<Int>, from previous: [ChatMessage], into base: [ChatMessage]) -> [ChatMessage] {
        guard !held.isEmpty else { return base }
        var ids = [String: Int]()
        var sends = [String: Int]()
        var echoes = [String: Int]()
        for index in base.indices.reversed() {
            let row = base[index]
            ids[row.id] = index
            sends[row.sendKey] = index
            if row.isEligibleForOutgoingEchoMatch, let clientId = row.clientMessageId {
                echoes[clientId] = index
            }
        }

        var slots = Array(repeating: [Int](), count: base.count + 1)
        var slot = base.count
        for index in previous.indices.reversed() {
            if held.contains(index) { slots[slot].append(index) }
            let row = previous[index]
            var anchor = min(ids[row.id] ?? base.count, sends[row.sendKey] ?? base.count)
            if row.isEligibleForOutgoingEchoMatch && row.isOptimistic {
                anchor = min(anchor, echoes[row.clientMessageId ?? row.id] ?? base.count)
            }
            if anchor < base.count { slot = anchor }
        }

        var merged = [ChatMessage]()
        merged.reserveCapacity(base.count + held.count)
        for index in slots.indices {
            for old in slots[index].reversed() { merged.append(previous[old]) }
            if index < base.count { merged.append(base[index]) }
        }
        return merged
    }
}
