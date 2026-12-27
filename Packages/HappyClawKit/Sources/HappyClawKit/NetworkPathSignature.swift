import Foundation
#if canImport(Network)
import Network
#endif

/// Value-type snapshot of a network path used to distinguish genuine path transitions
/// (Wi-Fi ↔ Cellular, switching Wi-Fi gateways, VPN toggle/switch, Low Data Mode, IPv4/IPv6/DNS)
/// from repeated `NWPathMonitor` callbacks reporting the exact same path.
///
/// Kept in memory only; never transmitted or persisted.
public struct HCNetworkPathSignature: Equatable, Hashable, Sendable {
    public enum Status: String, Equatable, Hashable, Sendable {
        case satisfied
        case unsatisfied
        case requiresConnection
    }

    public struct Interface: Equatable, Hashable, Sendable {
        public let type: String
        public let name: String

        public init(type: String, name: String) {
            self.type = type
            self.name = name
        }
    }

    public let status: Status
    public let interfaces: [Interface]
    /// Canonical sorted active interface types (`NWPath.usesInterfaceType`), ensuring a transport
    /// shift cannot be masked when `availableInterfaces` stays identical.
    public let usedInterfaceTypes: [String]
    /// Canonical sorted unique gateway endpoints so IPv4/IPv6 reordering does not trigger false diffs.
    public let gateways: [String]
    public let supportsIPv4: Bool
    public let supportsIPv6: Bool
    public let supportsDNS: Bool
    public let isExpensive: Bool
    public let isConstrained: Bool

    public init(
        status: Status,
        interfaces: [Interface],
        usedInterfaceTypes: [String]? = nil,
        gateways: [String] = [],
        supportsIPv4: Bool = true,
        supportsIPv6: Bool = false,
        supportsDNS: Bool = true,
        isExpensive: Bool = false,
        isConstrained: Bool = false
    ) {
        self.status = status
        var seenInterfaces = Set<Interface>()
        self.interfaces = interfaces
            .filter { seenInterfaces.insert($0).inserted }
            .sorted { ($0.type, $0.name) < ($1.type, $1.name) }
        self.usedInterfaceTypes = Array(Set(usedInterfaceTypes ?? interfaces.map(\.type))).sorted()
        self.gateways = Array(Set(gateways)).sorted()
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
        self.supportsDNS = supportsDNS
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }

    public var isSatisfied: Bool {
        status == .satisfied
    }

    /// Human-readable primary transport description derived from status and active `usedInterfaceTypes`.
    public var inferredInterfaceDescription: String {
        guard isSatisfied else { return "离线" }
        if usedInterfaceTypes.contains("wifi") { return "Wi-Fi" }
        if usedInterfaceTypes.contains("cellular") { return "蜂窝网络" }
        if usedInterfaceTypes.contains("wiredEthernet") { return "有线网络" }
        return "在线"
    }

    #if canImport(Network)
    public init(_ path: NWPath) {
        let mappedStatus: Status
        switch path.status {
        case .satisfied:
            mappedStatus = .satisfied
        case .unsatisfied:
            mappedStatus = .unsatisfied
        case .requiresConnection:
            mappedStatus = .requiresConnection
        @unknown default:
            mappedStatus = .unsatisfied
        }

        let mappedInterfaces = path.availableInterfaces.map { iface in
            Interface(type: Self.interfaceTypeName(iface.type), name: iface.name)
        }
        let allKnownTypes: [NWInterface.InterfaceType] = [.wifi, .cellular, .wiredEthernet, .loopback, .other]
        let usedTypes = allKnownTypes.compactMap { type in
            path.usesInterfaceType(type) ? Self.interfaceTypeName(type) : nil
        }
        let mappedGateways = path.gateways.map { "\($0)" }

        self.init(
            status: mappedStatus,
            interfaces: mappedInterfaces,
            usedInterfaceTypes: usedTypes,
            gateways: mappedGateways,
            supportsIPv4: path.supportsIPv4,
            supportsIPv6: path.supportsIPv6,
            supportsDNS: path.supportsDNS,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
    }

    static func interfaceTypeName(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .cellular: return "cellular"
        case .wiredEthernet: return "wiredEthernet"
        case .loopback: return "loopback"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }

    static func interfaceDescription(for path: NWPath) -> String {
        guard path.status == .satisfied else { return "离线" }
        if path.usesInterfaceType(.wifi) { return "Wi-Fi" }
        if path.usesInterfaceType(.cellular) { return "蜂窝网络" }
        if path.usesInterfaceType(.wiredEthernet) { return "有线网络" }
        return "在线"
    }
    #endif
}
