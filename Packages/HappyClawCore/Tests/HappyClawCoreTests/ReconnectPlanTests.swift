import Foundation
import Testing
@testable import HappyClawCore

@Suite("ReconnectPlan")
struct ReconnectPlanTests {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func context(
        signedIn: Bool = true,
        socket: HCReconnectSocketState = .connected,
        bootstrap: Bool = false,
        suspended: Bool = false,
        awaiting: Bool = false,
        lastResync: Date? = nil,
        now: Date? = nil
    ) -> HCReconnectContext {
        HCReconnectContext(
            isSignedIn: signedIn,
            socket: socket,
            liveBootstrapPending: bootstrap,
            wasSuspended: suspended,
            awaitingResumeAck: awaiting,
            lastResyncAt: lastResync,
            now: now ?? t0
        )
    }

    private static let allTriggers: [HCReconnectTrigger] = [
        .foreground, .networkRestored, .networkInterfaceChanged,
        .socketConnected(resuming: false), .socketConnected(resuming: true),
        .socketResumed(gap: false), .socketResumed(gap: true),
        .resumeAckTimeout, .unlock, .sequenceGap,
    ]
    private static let allSockets: [HCReconnectSocketState] = [
        .connected, .connecting, .backoff, .disconnected, .unavailable,
    ]

    @Test("Signed out: every trigger does nothing")
    func signedOut() {
        for trigger in Self.allTriggers {
            for socket in Self.allSockets {
                let ctx = context(signedIn: false, socket: socket, suspended: true, awaiting: true)
                #expect(HCReconnectPlan.actions(for: trigger, in: ctx).isEmpty)
            }
        }
    }

    @Test("Unlock never syncs, whatever the state")
    func unlock() {
        for socket in Self.allSockets {
            for suspended in [false, true] {
                for awaiting in [false, true] {
                    let ctx = context(socket: socket, suspended: suspended, awaiting: awaiting)
                    #expect(HCReconnectPlan.actions(for: .unlock, in: ctx).isEmpty)
                }
            }
        }
    }

    @Test("Foreground without a prior suspension does nothing")
    func foregroundRequiresSuspension() {
        for socket in Self.allSockets {
            #expect(HCReconnectPlan.actions(for: .foreground, in: context(socket: socket)).isEmpty)
        }
        // Alive probe triggers one debounced silent catch-up resync without reconnecting.
        #expect(HCReconnectPlan.actions(for: .socketProbeAlive, in: context(socket: .connected)) == [.resync(HCSyncDomain.all)])
        let justSynced = context(socket: .connected, lastResync: t0.addingTimeInterval(-0.5))
        #expect(HCReconnectPlan.actions(for: .socketProbeAlive, in: justSynced).isEmpty)
    }

    @Test("Foreground after a suspension: socket decides, never pulls inline")
    func foregroundTable() {
        let expected: [(HCReconnectSocketState, [HCReconnectAction])] = [
            (.connected, [.probeSocket]),
            (.backoff, [.resumeSocket]),
            (.disconnected, [.resumeSocket]),
            (.connecting, []),
            (.unavailable, [.resync(HCSyncDomain.all)]),
        ]
        for (socket, actions) in expected {
            #expect(HCReconnectPlan.actions(for: .foreground, in: context(socket: socket, suspended: true)) == actions)
        }
    }

    @Test("A pending live bootstrap is completed instead")
    func pendingBootstrap() {
        for socket in Self.allSockets {
            let ctx = context(socket: socket, bootstrap: true, suspended: true)
            #expect(HCReconnectPlan.actions(for: .foreground, in: ctx) == [.completeBootstrap])
            #expect(HCReconnectPlan.actions(for: .networkRestored, in: ctx) == [.completeBootstrap])
        }
    }

    @Test("Network restored acts only without a live socket")
    func networkRestoredTable() {
        let expected: [(HCReconnectSocketState, [HCReconnectAction])] = [
            (.connected, []),
            (.connecting, []),
            (.backoff, [.resumeSocket]),
            (.disconnected, [.resumeSocket]),
            (.unavailable, [.resync(HCSyncDomain.all)]),
        ]
        for (socket, actions) in expected {
            #expect(HCReconnectPlan.actions(for: .networkRestored, in: context(socket: socket)) == actions)
        }
    }

    @Test("A resuming connect arms the ack timer and pulls nothing yet")
    func resumingConnect() {
        let ctx = context(suspended: true)
        #expect(HCReconnectPlan.actions(for: .socketConnected(resuming: true), in: ctx) == [.armResumeAckTimer])
    }

    @Test("A fresh connect pulls once and cancels a stale ack wait")
    func freshConnect() {
        #expect(HCReconnectPlan.actions(for: .socketConnected(resuming: false), in: context())
            == [.resync(HCSyncDomain.all)])
        #expect(HCReconnectPlan.actions(for: .socketConnected(resuming: false), in: context(awaiting: true))
            == [.cancelResumeAckTimer, .resync(HCSyncDomain.all)])
    }

    @Test("Ack gap:false pulls nothing; gap:true pulls once")
    func ackOutcomes() {
        let awaiting = context(awaiting: true)
        #expect(HCReconnectPlan.actions(for: .socketResumed(gap: false), in: awaiting) == [.cancelResumeAckTimer])
        #expect(HCReconnectPlan.actions(for: .socketResumed(gap: true), in: awaiting)
            == [.cancelResumeAckTimer, .resync(HCSyncDomain.all)])
    }

    @Test("An ack that is not awaited (fresh connect, or after the timeout) adds nothing")
    func unawaitedAck() {
        #expect(HCReconnectPlan.actions(for: .socketResumed(gap: false), in: context()).isEmpty)
        #expect(HCReconnectPlan.actions(for: .socketResumed(gap: true), in: context()).isEmpty)
    }

    @Test("A live sequence gap always pulls, with or without a pending handshake, on any socket")
    func sequenceGapAlwaysPulls() {
        for socket in Self.allSockets {
            #expect(HCReconnectPlan.actions(for: .sequenceGap, in: context(socket: socket))
                == [.resync(HCSyncDomain.all)])
            #expect(HCReconnectPlan.actions(for: .sequenceGap, in: context(socket: socket, awaiting: true))
                == [.cancelResumeAckTimer, .resync(HCSyncDomain.all)])
        }
    }

    @Test("A missing ack pulls once")
    func ackTimeout() {
        #expect(HCReconnectPlan.actions(for: .resumeAckTimeout, in: context(awaiting: true))
            == [.resync(HCSyncDomain.all)])
        #expect(HCReconnectPlan.actions(for: .resumeAckTimeout, in: context()).isEmpty)
    }

    @Test("Fresh connect followed by its gap:false ack yields exactly one resync")
    func freshConnectThenAck() {
        let first = HCReconnectPlan.actions(for: .socketConnected(resuming: false), in: context())
        let second = HCReconnectPlan.actions(for: .socketResumed(gap: false), in: context(lastResync: t0))
        #expect((first + second).filter { if case .resync = $0 { true } else { false } }.count == 1)
    }

    @Test("Speculative resyncs inside the debounce collapse")
    func debounce() {
        let soon = context(socket: .unavailable, suspended: true, lastResync: t0, now: t0.addingTimeInterval(1.5))
        #expect(HCReconnectPlan.actions(for: .foreground, in: soon).isEmpty)
        #expect(HCReconnectPlan.actions(for: .networkRestored, in: soon).isEmpty)

        let later = context(socket: .unavailable, suspended: true, lastResync: t0, now: t0.addingTimeInterval(2.5))
        #expect(HCReconnectPlan.actions(for: .foreground, in: later) == [.resync(HCSyncDomain.all)])
    }

    @Test("Evidence-backed resyncs ignore the debounce")
    func evidenceIgnoresDebounce() {
        let soon = context(awaiting: true, lastResync: t0, now: t0.addingTimeInterval(0.5))
        #expect(HCReconnectPlan.actions(for: .socketResumed(gap: true), in: soon).contains(.resync(HCSyncDomain.all)))
        #expect(HCReconnectPlan.actions(for: .resumeAckTimeout, in: soon) == [.resync(HCSyncDomain.all)])
        #expect(HCReconnectPlan.actions(for: .socketConnected(resuming: false), in: soon).contains(.resync(HCSyncDomain.all)))
    }

    @Test("A clock that went backwards never suppresses a pull")
    func backwardsClock() {
        let ctx = context(socket: .unavailable, suspended: true, lastResync: t0, now: t0.addingTimeInterval(-60))
        #expect(HCReconnectPlan.actions(for: .foreground, in: ctx) == [.resync(HCSyncDomain.all)])
    }

    @Test("Interface change while connected cycles the socket; connecting waits; no socket pulls (debounced)")
    func interfaceChanged() {
        #expect(HCReconnectPlan.actions(for: .networkInterfaceChanged, in: context(socket: .connected)) == [.resumeSocket])
        #expect(HCReconnectPlan.actions(for: .networkInterfaceChanged, in: context(socket: .backoff)) == [.resumeSocket])
        #expect(HCReconnectPlan.actions(for: .networkInterfaceChanged, in: context(socket: .disconnected)) == [.resumeSocket])
        #expect(HCReconnectPlan.actions(for: .networkInterfaceChanged, in: context(socket: .connecting)).isEmpty)
        #expect(HCReconnectPlan.actions(for: .networkInterfaceChanged, in: context(bootstrap: true)) == [.completeBootstrap])
        #expect(HCReconnectPlan.actions(for: .networkInterfaceChanged, in: context(socket: .unavailable)) == [.resync(HCSyncDomain.all)])
        #expect(HCReconnectPlan.actions(for: .networkInterfaceChanged, in: context(socket: .unavailable, lastResync: t0.addingTimeInterval(-1))).isEmpty)
        // A plain restore still leaves a connected socket alone.
        #expect(HCReconnectPlan.actions(for: .networkRestored, in: context(socket: .connected)).isEmpty)
    }
}
