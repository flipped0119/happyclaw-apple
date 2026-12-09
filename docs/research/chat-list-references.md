# Chat list: reference comparison (Issue #84 / #90)

Ideas only. Telegram-iOS (GPL) and Signal-iOS (AGPL) were read for design, no code copied.

| Scenario | Telegram ListView | Signal ConversationView | Hermex (SwiftUI) | HappyClaw |
|---|---|---|---|---|
| Foreground return | No reload; the node tree stays and only diffs apply | No foreground hook; the collection view keeps its cells | Inbox reconnects on `.active`; the transcript view is untouched | Settle lightly first (re-pin or re-anchor); remount only if the viewport stays stuck after the budget |
| App Lock unlock | n/a | n/a | n/a | R0-2.10: unlock is not a resume signal; keep the last frame and apply at most one diff |
| Cold start | Renders from the local DB first | Load window around the last-read position from the DB | Offline cache before the network | Gap: per-account launch snapshot (#90 §3.x) not built yet |
| Keyboard | Insets animated with the list transform | `targetContentOffset` keeps the distance from the bottom | `defaultScrollAnchor(.bottom)` | Intent `.keyboardShown`, cancels the previous follow |
| Streaming pin | Inverted list: the bottom is offset 0 | `bottomForNewMessage` scroll action | Follows only while `isFollowing` | `followBottom` only while following; user intent exits it |
| Prepend | Offset compensation inside the same layout transaction | Scroll continuity token anchored on an interaction id | `holdPosition` then scroll to the anchor | Pagination ticket (session + epoch) plus anchor restore |

## Conclusions

1. None of the three remounts the list on foreground or unlock; white screens come from destroying the surface. Ours keeps the remount only as the last fallback after a stuck settle, which matches in spirit; the target (UICollectionView engine) removes it.
2. Continuity is a pre-layout decision (Signal's `targetContentOffset`, Telegram's layout transaction), not a post-hoc `scrollTo` after a sleep. Our controller now waits on an injected clock; the UICollectionView adapter should move to layout-time anchoring.
3. Still missing: launch snapshot for cold start, and a DEBUG RenderProbe whose target, still to be verified, is that toggling `isSending` evaluates 0 row bodies.
