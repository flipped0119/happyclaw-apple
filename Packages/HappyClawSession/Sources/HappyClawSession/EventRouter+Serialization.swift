import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension EventRouter {
    // MARK: - Routing Gate (FIFO, re-entrancy safe)

    func acquireRouteGate() async {
        guard routeGateHeld else {
            routeGateHeld = true
            return
        }
        await withCheckedContinuation { routeGateWaiters.append($0) }
    }

    func releaseRouteGate() {
        if routeGateWaiters.isEmpty {
            routeGateHeld = false
        } else {
            // Hand the gate straight to the next waiter so ordering stays FIFO.
            routeGateWaiters.removeFirst().resume()
        }
    }

    // MARK: - Connection Lifecycle

    /// A fresh (non-resuming) connection starts a new server sequence for this client: the next
    /// sequenced frame becomes the baseline instead of being compared with the persisted cursor.
    /// The full domain resync triggered by `.socketConnected` covers anything missed meanwhile.
    public func beginFreshConnection() {
        abortResyncBuffering()
        adoptNextSequenceAsBaseline = true
    }

    /// Leaves resync buffering without replaying. Buffered frames are dropped; the cursor keeps
    /// its last committed value, so the next sequenced frame re-detects the gap.
    public func abortResyncBuffering() {
        isBufferingForResync = false
        resyncBuffer.removeAll()
        pendingResyncTargetCursor = nil
        pendingResyncTargetStreamId = nil
        resyncContiguousSeq = nil
        resyncSequenceFrozen = false
        resyncBufferDroppedFrame = false
        resyncGeneration += 1
        resyncWatchdogTask?.cancel()
        resyncWatchdogTask = nil
    }

    /// Routes one frame from `HappyClawWebSocketClient.frames()`: a `ws_resume_ack` goes through
    /// `handleResumeAck`, everything else through `route(frame:)`. An in-sync ack is projected
    /// once as `.resumed(gap: false)`; a gap ack is reported only through `eventRouterDidDetectGap`,
    /// so each reconnect triggers at most one resync.
    public func route(socketFrame frame: HappyClawSocketFrame) async throws {
        if let ack = frame.resumeAck {
            let decision = try await handleResumeAck(WSResumeAckPayload(
                afterSeq: ack.afterSeq,
                latestSeq: ack.latestSeq,
                replayed: ack.replayed,
                gap: ack.gap,
                streamId: ack.streamId
            ))
            if case .inSync = decision {
                projectCommitted(.resumed(replayed: ack.replayed, gap: false))
            }
            return
        }
        try await route(frame: SequencedSocketFrame(seq: frame.seq, streamId: frame.streamId, event: frame.event))
    }

    /// Serial consumer for the production WebSocket loop: one frame at a time, in arrival order.
    /// A fresh connection resets the sequence baseline before its lifecycle event is routed.
    public func consume(socketFrame frame: HappyClawSocketFrame) async {
        if case .connected(resuming: false) = frame.event {
            beginFreshConnection()
        }
        do {
            try await route(socketFrame: frame)
        } catch {
            HCDiagnosticSink.record(
                category: .websocket,
                level: .error,
                title: "EventRouter failed to route WebSocket frame",
                detail: "seq=\(frame.seq.map(String.init) ?? "nil") error=\(error.localizedDescription)"
            )
        }
    }
}
