import Foundation
import Testing
@testable import HappyClawKit

@Suite("HCNetworkPathSignature & HCNetworkPathMonitor deduplication")
@MainActor
struct NetworkPathSignatureTests {
    private static let wifiA = HCNetworkPathSignature(
        status: .satisfied,
        interfaces: [.init(type: "wifi", name: "en0")],
        gateways: ["192.0.2.1:0"],
        supportsIPv4: true,
        supportsIPv6: false,
        supportsDNS: true,
        isExpensive: false,
        isConstrained: false
    )

    private static let wifiB = HCNetworkPathSignature(
        status: .satisfied,
        interfaces: [.init(type: "wifi", name: "en0")],
        gateways: ["198.51.100.1:0"],
        supportsIPv4: true,
        supportsIPv6: false,
        supportsDNS: true,
        isExpensive: false,
        isConstrained: false
    )

    private static let cellular = HCNetworkPathSignature(
        status: .satisfied,
        interfaces: [.init(type: "cellular", name: "pdp_ip0")],
        gateways: ["203.0.113.1:0"],
        supportsIPv4: true,
        supportsIPv6: true,
        supportsDNS: true,
        isExpensive: true,
        isConstrained: false
    )

    private static let wifiWithVPN = HCNetworkPathSignature(
        status: .satisfied,
        interfaces: [.init(type: "wifi", name: "en0"), .init(type: "other", name: "utun3")],
        gateways: ["192.0.2.1:0"],
        supportsIPv4: true,
        supportsIPv6: false,
        supportsDNS: true,
        isExpensive: false,
        isConstrained: false
    )

    private static let wifiWithOtherVPN = HCNetworkPathSignature(
        status: .satisfied,
        interfaces: [.init(type: "wifi", name: "en0"), .init(type: "other", name: "utun4")],
        gateways: ["192.0.2.1:0"],
        supportsIPv4: true,
        supportsIPv6: false,
        supportsDNS: true,
        isExpensive: false,
        isConstrained: false
    )

    private static let wifiLowDataMode = HCNetworkPathSignature(
        status: .satisfied,
        interfaces: [.init(type: "wifi", name: "en0")],
        gateways: ["192.0.2.1:0"],
        supportsIPv4: true,
        supportsIPv6: false,
        supportsDNS: true,
        isExpensive: false,
        isConstrained: true
    )

    private static let offline = HCNetworkPathSignature(
        status: .unsatisfied,
        interfaces: [],
        gateways: [],
        supportsIPv4: false,
        supportsIPv6: false,
        supportsDNS: false,
        isExpensive: false,
        isConstrained: false
    )

    private final class MutableClock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    @Test("100 identical path updates emit 0 interface changes, 0 restores, and suppress duplicate logs")
    func hundredIdenticalPathUpdatesTriggerZeroNotifications() async {
        let clock = MutableClock()
        let monitor = HCNetworkPathMonitor(
            debounce: .zero,
            now: { clock.now },
            sleep: { _ in }
        )
        var restoredCount = 0
        var interfaceChangedCount = 0
        monitor.configureHandlersForTesting(
            onRestored: { restoredCount += 1 },
            onInterfaceChanged: { interfaceChangedCount += 1 }
        )

        // Initial path observation should record state without firing notifications.
        #expect(monitor.handlePathUpdate(Self.wifiA))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(restoredCount == 0)
        #expect(interfaceChangedCount == 0)
        #expect(monitor.isSatisfied)
        #expect(monitor.interfaceDescription == "Wi-Fi")

        for _ in 0..<100 {
            #expect(!monitor.handlePathUpdate(Self.wifiA))
        }
        await monitor.flushPendingInterfaceChangeForTesting()

        #expect(monitor.unchangedPathUpdateCount == 100)
        #expect(interfaceChangedCount == 0)
        #expect(restoredCount == 0)
    }

    @Test("Real path changes (Wi-Fi/Cellular, Wi-Fi gateway, VPN toggle/switch, Low Data Mode) each notify once")
    func genuinePathTransitionsEachNotifyOnce() async {
        let clock = MutableClock()
        let monitor = HCNetworkPathMonitor(
            debounce: .zero,
            now: { clock.now },
            sleep: { _ in }
        )
        var interfaceChangedCount = 0
        var restoredCount = 0
        monitor.configureHandlersForTesting(
            onRestored: { restoredCount += 1 },
            onInterfaceChanged: { interfaceChangedCount += 1 }
        )

        // Initial Wi-Fi A
        #expect(monitor.handlePathUpdate(Self.wifiA))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 0)

        // 1. Wi-Fi A -> Cellular
        clock.advance(20)
        #expect(monitor.handlePathUpdate(Self.cellular))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 1)
        #expect(monitor.interfaceDescription == "蜂窝网络")

        // 2. Cellular -> Wi-Fi A
        clock.advance(20)
        #expect(monitor.handlePathUpdate(Self.wifiA))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 2)
        #expect(monitor.interfaceDescription == "Wi-Fi")

        // 3. Wi-Fi A -> Wi-Fi B (different gateway on same en0)
        clock.advance(20)
        #expect(monitor.handlePathUpdate(Self.wifiB))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 3)

        // 4. Wi-Fi B -> Wi-Fi A + VPN on
        clock.advance(20)
        #expect(monitor.handlePathUpdate(Self.wifiWithVPN))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 4)

        // 5. VPN switch (utun3 -> utun4)
        clock.advance(20)
        #expect(monitor.handlePathUpdate(Self.wifiWithOtherVPN))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 5)

        // 6. VPN off (back to Wi-Fi A)
        clock.advance(20)
        #expect(monitor.handlePathUpdate(Self.wifiA))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 6)

        // 7. Low Data Mode enabled (isConstrained false -> true)
        clock.advance(20)
        #expect(monitor.handlePathUpdate(Self.wifiLowDataMode))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 7)

        // Repeating Low Data Mode signature triggers nothing more
        #expect(!monitor.handlePathUpdate(Self.wifiLowDataMode))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 7)
        // Restored fired only when interfaceDescription changed (Wi-Fi <-> Cellular), not on gateway/VPN/Low Data Mode.
        #expect(restoredCount == 2)
    }

    @Test("Offline to online transition triggers immediate restoration without duplicate interface change")
    func offlineToOnlineRestoresImmediatelyAndDeduplicatesOfflineRepeats() async {
        let clock = MutableClock()
        let monitor = HCNetworkPathMonitor(
            debounce: .zero,
            now: { clock.now },
            sleep: { _ in }
        )
        var restoredCount = 0
        var interfaceChangedCount = 0
        monitor.configureHandlersForTesting(
            onRestored: { restoredCount += 1 },
            onInterfaceChanged: { interfaceChangedCount += 1 }
        )

        #expect(monitor.handlePathUpdate(Self.wifiA))
        #expect(restoredCount == 0)

        // Drop offline; repeat offline 20 times.
        #expect(monitor.handlePathUpdate(Self.offline))
        for _ in 0..<20 {
            #expect(!monitor.handlePathUpdate(Self.offline))
        }
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(!monitor.isSatisfied)
        #expect(monitor.interfaceDescription == "离线")
        #expect(restoredCount == 0)
        #expect(interfaceChangedCount == 0)
        #expect(monitor.unchangedPathUpdateCount == 20)

        // Return online on the exact same Wi-Fi A signature as before the outage.
        #expect(monitor.handlePathUpdate(Self.wifiA))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(monitor.isSatisfied)
        #expect(monitor.interfaceDescription == "Wi-Fi")
        #expect(restoredCount == 1)
        #expect(interfaceChangedCount == 0)
    }

    @Test("Signature equality distinguishes IPv4, IPv6, DNS, expensive, constrained, usedInterfaceTypes, and normalizes gateways")
    func signatureDistinguishesAllFields() {
        let base = Self.wifiA
        #expect(base != HCNetworkPathSignature(status: .requiresConnection, interfaces: base.interfaces, gateways: base.gateways))
        #expect(base != HCNetworkPathSignature(status: .satisfied, interfaces: base.interfaces, gateways: base.gateways, supportsIPv4: false))
        #expect(base != HCNetworkPathSignature(status: .satisfied, interfaces: base.interfaces, gateways: base.gateways, supportsIPv6: true))
        #expect(base != HCNetworkPathSignature(status: .satisfied, interfaces: base.interfaces, gateways: base.gateways, supportsDNS: false))
        #expect(base != HCNetworkPathSignature(status: .satisfied, interfaces: base.interfaces, gateways: base.gateways, isExpensive: true))
        #expect(base != HCNetworkPathSignature(status: .satisfied, interfaces: base.interfaces, gateways: base.gateways, isConstrained: true))
        #expect(base != HCNetworkPathSignature(status: .satisfied, interfaces: base.interfaces, usedInterfaceTypes: ["cellular"], gateways: base.gateways))

        // Gateway order and duplicates normalize to identical signatures so IPv4/IPv6 reordering never flaps.
        let orderedA = HCNetworkPathSignature(status: .satisfied, interfaces: base.interfaces, gateways: ["192.0.2.1:0", "fe80::1:0"])
        let orderedB = HCNetworkPathSignature(status: .satisfied, interfaces: base.interfaces, gateways: ["fe80::1:0", "192.0.2.1:0", "fe80::1:0"])
        #expect(orderedA == orderedB)

        // Interface order and duplicates also canonicalize so multi-interface reordering never triggers false reconnects.
        let ifaceA = HCNetworkPathSignature(
            status: .satisfied,
            interfaces: [.init(type: "wifi", name: "en0"), .init(type: "other", name: "utun3")],
            gateways: base.gateways
        )
        let ifaceB = HCNetworkPathSignature(
            status: .satisfied,
            interfaces: [.init(type: "other", name: "utun3"), .init(type: "wifi", name: "en0"), .init(type: "wifi", name: "en0")],
            gateways: base.gateways
        )
        #expect(ifaceA == ifaceB)

        // Explicit usedInterfaceTypes governs inferredInterfaceDescription (e.g., Wi-Fi Assist active on cellular).
        let wifiAssist = HCNetworkPathSignature(
            status: .satisfied,
            interfaces: [.init(type: "wifi", name: "en0"), .init(type: "cellular", name: "pdp_ip0")],
            usedInterfaceTypes: ["cellular"]
        )
        #expect(wifiAssist.inferredInterfaceDescription == "蜂窝网络")
    }

    @Test("Debounce coalesces rapid path burst, rate-limit defers trailing edge, and offline cancels pending change")
    func debounceCoalescingRateLimitAndOfflineCancellation() async {
        let clock = MutableClock()
        final class SleepRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var requested: [Duration] = []
            func record(_ d: Duration) { lock.withLock { requested.append(d) } }
        }
        let sleeps = SleepRecorder()
        let monitor = HCNetworkPathMonitor(
            debounce: .milliseconds(500),
            now: { clock.now },
            sleep: { duration in
                sleeps.record(duration)
                await Task.yield()
            }
        )
        var interfaceChangedCount = 0
        monitor.configureHandlersForTesting(
            onRestored: {},
            onInterfaceChanged: { interfaceChangedCount += 1 }
        )

        #expect(monitor.handlePathUpdate(Self.wifiA))

        // Rapid burst of 3 distinct paths synchronously before debounce fires -> coalesces into 1 callback.
        #expect(monitor.handlePathUpdate(Self.wifiB))
        #expect(monitor.handlePathUpdate(Self.wifiWithVPN))
        #expect(monitor.handlePathUpdate(Self.wifiWithOtherVPN))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 1)

        // Next change inside 10s rate-limit window (3s elapsed) waits for the 7s trailing edge and still delivers.
        clock.advance(3)
        #expect(monitor.handlePathUpdate(Self.wifiLowDataMode))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 2)
        #expect(sleeps.requested.contains(.seconds(7)))

        // Going offline before a pending debounced interface change completes cancels it.
        clock.advance(20)
        #expect(monitor.handlePathUpdate(Self.wifiA))
        #expect(monitor.handlePathUpdate(Self.offline))
        await monitor.flushPendingInterfaceChangeForTesting()
        #expect(interfaceChangedCount == 2)
    }
}
