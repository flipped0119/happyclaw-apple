import Foundation
import Testing
@testable import HappyClawCore

@Suite("Reconnect plan (one resume entry point)")
struct ReconnectPlanTests {
    private static let t0 = Date(timeIntervalSince1970: 1_000_000)
    private static let all = HCReconnectAction.resync(Set(HCSyncDomain.allCases))

    private func context(
        signedIn: Bool = true,
        socket: HCReconnectSocketState = .connected,
        bootstrapPending: Bool = false,
        suspended: Bool = true,
        lastResync: Date? = nil,
        now: Date = t0
    ) -> HCReconnectContext {
        HCReconnectContext(
            isSignedIn: signedIn,
            socket: socket,
            liveBootstrapPending: bootstrapPending,
            wasSuspended: suspended,
            lastResyncAt: lastResync,
            now: now
        )
    }

    struct Row: CustomTestStringConvertible, Sendable {
        let trigger: HCReconnectTrigger
        let socket: HCReconnectSocketState
        let suspended: Bool
        let expected: HCReconnectAction
        var testDescription: String { "\(trigger) socket=\(socket) suspended=\(suspended) → \(expected)" }
    }

    static let table: [Row] = [
        // Foreground after a background trip reconnects; the socket outcome decides the pull.
        Row(trigger: .foreground, socket: .connected, suspended: true, expected: .forceReconnect),
        Row(trigger: .foreground, socket: .disconnected, suspended: true, expected: .forceReconnect),
        Row(trigger: .foreground, socket: .connecting, suspended: true, expected: .forceReconnect),
        // No socket (demo): foreground pulls directly, once.
        Row(trigger: .foreground, socket: .unavailable, suspended: true, expected: all),
        // inactive → active without a background trip is not a resume (R0 2.3).
        Row(trigger: .foreground, socket: .connected, suspended: false, expected: .none),
        Row(trigger: .foreground, socket: .unavailable, suspended: false, expected: .none),
        // Unlock is not a resume, whatever the socket or phase (R0 2.10).
        Row(trigger: .unlock, socket: .connected, suspended: true, expected: .none),
        Row(trigger: .unlock, socket: .disconnected, suspended: true, expected: .none),
        Row(trigger: .unlock, socket: .unavailable, suspended: false, expected: .none),
        // A resumed stream without a gap pulls nothing; a gap or a fresh connect pulls once.
        Row(trigger: .socketResumed(gap: false), socket: .connected, suspended: true, expected: .none),
        Row(trigger: .socketResumed(gap: true), socket: .connected, suspended: true, expected: all),
        Row(trigger: .socketConnected, socket: .connected, suspended: true, expected: all),
        Row(trigger: .socketConnected, socket: .connected, suspended: false, expected: all),
        // Network restored only reconnects a socket that is down.
        Row(trigger: .networkRestored, socket: .connected, suspended: false, expected: .none),
        Row(trigger: .networkRestored, socket: .connecting, suspended: false, expected: .none),
        Row(trigger: .networkRestored, socket: .disconnected, suspended: false, expected: .forceReconnect),
        Row(trigger: .networkRestored, socket: .unavailable, suspended: false, expected: all),
    ]

    @Test("Trigger × socket × phase table", arguments: table)
    func decisionTable(row: Row) {
        #expect(HCReconnectPlan.action(for: row.trigger, in: context(socket: row.socket, suspended: row.suspended)) == row.expected)
    }

    @Test("Signed out never syncs")
    func signedOut() {
        for trigger in [HCReconnectTrigger.foreground, .networkRestored, .socketConnected, .socketResumed(gap: true), .unlock] {
            #expect(HCReconnectPlan.action(for: trigger, in: context(signedIn: false)) == .none)
        }
    }

    @Test("A pending live bootstrap is completed instead of reconnecting")
    func bootstrapPending() {
        #expect(HCReconnectPlan.action(for: .foreground, in: context(socket: .disconnected, bootstrapPending: true)) == .completeBootstrap)
        #expect(HCReconnectPlan.action(for: .networkRestored, in: context(socket: .disconnected, bootstrapPending: true)) == .completeBootstrap)
        // Not a resume: a bounce without a background trip still does nothing.
        #expect(HCReconnectPlan.action(for: .foreground, in: context(bootstrapPending: true, suspended: false)) == .none)
    }

    @Test("Back-to-back resync triggers collapse into one")
    func debounce() {
        let last = Self.t0
        let soon = last.addingTimeInterval(HCReconnectPlan.resyncDebounce - 0.5)
        let later = last.addingTimeInterval(HCReconnectPlan.resyncDebounce + 0.5)
        #expect(HCReconnectPlan.action(for: .socketResumed(gap: true), in: context(lastResync: last, now: soon)) == .none)
        #expect(HCReconnectPlan.action(for: .socketConnected, in: context(lastResync: last, now: soon)) == .none)
        #expect(HCReconnectPlan.action(for: .socketConnected, in: context(lastResync: last, now: later)) == Self.all)
        // A clock that went backwards never suppresses a pull.
        #expect(HCReconnectPlan.action(for: .socketConnected, in: context(lastResync: later, now: last)) == Self.all)
    }

    @Test("Locked foreground sequence resumes exactly once")
    func lockedSequence() {
        // background → foreground (gate shows) → socket resumes with gap → unlock.
        let actions: [HCReconnectAction] = [
            HCReconnectPlan.action(for: .foreground, in: context(socket: .connected)),
            HCReconnectPlan.action(for: .socketResumed(gap: true), in: context(socket: .connected, suspended: false)),
            HCReconnectPlan.action(for: .unlock, in: context(socket: .connected, suspended: false, lastResync: Self.t0, now: Self.t0.addingTimeInterval(5))),
        ]
        #expect(actions.filter { if case .resync = $0 { return true } else { return false } }.count == 1)
        #expect(actions.filter { $0 == .forceReconnect }.count == 1)
    }
}
