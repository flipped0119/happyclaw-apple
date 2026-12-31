import Foundation

/// Strongly typed `UserDefaults` preference descriptor bundling its storage key name, default
/// value, and typed codec. Eliminates scattered string literals and divergent defaults across
/// services and stores.
///
/// Use with `UserDefaults.hcPref(_:)`, `UserDefaults.hcHasPref(_:)`,
/// `UserDefaults.hcSetPref(_:for:)`, and `UserDefaults.hcRemovePref(_:)`.
public struct PrefKey<Value: Equatable & Sendable>: Sendable {
    public let name: String
    public let defaultValue: Value
    public let readRaw: @Sendable (UserDefaults) -> Value
    public let writeRaw: @Sendable (UserDefaults, Value) -> Void

    public init(
        _ name: String,
        default defaultValue: Value,
        read: @escaping @Sendable (UserDefaults) -> Value,
        write: @escaping @Sendable (UserDefaults, Value) -> Void
    ) {
        self.name = name
        self.defaultValue = defaultValue
        self.readRaw = read
        self.writeRaw = write
    }
}

// MARK: - Primitive & Collection Preference Keys

public extension PrefKey where Value == Bool {
    init(_ name: String, default defaultValue: Bool = false) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.object(forKey: name) == nil ? defaultValue : $0.bool(forKey: name) },
            write: { $0.set($1, forKey: name) }
        )
    }
}

public extension PrefKey where Value == Int {
    init(_ name: String, default defaultValue: Int = 0) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.object(forKey: name) == nil ? defaultValue : $0.integer(forKey: name) },
            write: { $0.set($1, forKey: name) }
        )
    }
}

public extension PrefKey where Value == Double {
    init(_ name: String, default defaultValue: Double = 0) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.object(forKey: name) == nil ? defaultValue : $0.double(forKey: name) },
            write: { $0.set($1, forKey: name) }
        )
    }
}

public extension PrefKey where Value == String {
    init(_ name: String, default defaultValue: String = "") {
        self.init(
            name,
            default: defaultValue,
            read: { $0.string(forKey: name) ?? defaultValue },
            write: { $0.set($1, forKey: name) }
        )
    }
}

public extension PrefKey where Value == [String] {
    init(_ name: String, default defaultValue: [String] = []) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.stringArray(forKey: name) ?? defaultValue },
            write: { $0.set($1, forKey: name) }
        )
    }
}

public extension PrefKey where Value == Data {
    init(_ name: String, default defaultValue: Data = Data()) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.data(forKey: name) ?? defaultValue },
            write: { $0.set($1, forKey: name) }
        )
    }
}

public extension PrefKey where Value == [String: TimeInterval] {
    init(_ name: String, default defaultValue: [String: TimeInterval] = [:]) {
        self.init(
            name,
            default: defaultValue,
            read: { ($0.dictionary(forKey: name) as? [String: TimeInterval]) ?? defaultValue },
            write: { $0.set($1, forKey: name) }
        )
    }
}

// MARK: - Optional Preference Keys

public extension PrefKey where Value == Bool? {
    init(_ name: String, default defaultValue: Bool? = nil) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.object(forKey: name) == nil ? defaultValue : $0.bool(forKey: name) },
            write: { store, value in
                if let value { store.set(value, forKey: name) } else { store.removeObject(forKey: name) }
            }
        )
    }
}

public extension PrefKey where Value == Int? {
    init(_ name: String, default defaultValue: Int? = nil) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.object(forKey: name) == nil ? defaultValue : $0.integer(forKey: name) },
            write: { store, value in
                if let value { store.set(value, forKey: name) } else { store.removeObject(forKey: name) }
            }
        )
    }
}

public extension PrefKey where Value == Double? {
    init(_ name: String, default defaultValue: Double? = nil) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.object(forKey: name) == nil ? defaultValue : $0.double(forKey: name) },
            write: { store, value in
                if let value { store.set(value, forKey: name) } else { store.removeObject(forKey: name) }
            }
        )
    }
}

public extension PrefKey where Value == String? {
    init(_ name: String, default defaultValue: String? = nil) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.string(forKey: name) ?? defaultValue },
            write: { store, value in
                if let value { store.set(value, forKey: name) } else { store.removeObject(forKey: name) }
            }
        )
    }
}

public extension PrefKey where Value == [String]? {
    init(_ name: String, default defaultValue: [String]? = nil) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.stringArray(forKey: name) ?? defaultValue },
            write: { store, value in
                if let value { store.set(value, forKey: name) } else { store.removeObject(forKey: name) }
            }
        )
    }
}

public extension PrefKey where Value == Data? {
    init(_ name: String, default defaultValue: Data? = nil) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.data(forKey: name) ?? defaultValue },
            write: { store, value in
                if let value { store.set(value, forKey: name) } else { store.removeObject(forKey: name) }
            }
        )
    }
}

// MARK: - RawRepresentable Preference Keys

public extension PrefKey where Value: RawRepresentable, Value.RawValue == String {
    init(_ name: String, default defaultValue: Value) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.string(forKey: name).flatMap(Value.init(rawValue:)) ?? defaultValue },
            write: { $0.set($1.rawValue, forKey: name) }
        )
    }
}

public extension PrefKey where Value: RawRepresentable, Value.RawValue == Int {
    init(_ name: String, default defaultValue: Value) {
        self.init(
            name,
            default: defaultValue,
            read: { $0.object(forKey: name) == nil ? defaultValue : (Value(rawValue: $0.integer(forKey: name)) ?? defaultValue) },
            write: { $0.set($1.rawValue, forKey: name) }
        )
    }
}

public extension PrefKey {
    static func optionalRaw<Raw: RawRepresentable & Equatable & Sendable>(
        _ name: String,
        default defaultValue: Raw? = nil
    ) -> PrefKey<Raw?> where Value == Raw?, Raw.RawValue == String {
        PrefKey<Raw?>(
            name,
            default: defaultValue,
            read: { $0.string(forKey: name).flatMap(Raw.init(rawValue:)) ?? defaultValue },
            write: { store, value in
                if let value { store.set(value.rawValue, forKey: name) } else { store.removeObject(forKey: name) }
            }
        )
    }

    static func optionalRaw<Raw: RawRepresentable & Equatable & Sendable>(
        _ name: String,
        default defaultValue: Raw? = nil
    ) -> PrefKey<Raw?> where Value == Raw?, Raw.RawValue == Int {
        PrefKey<Raw?>(
            name,
            default: defaultValue,
            read: { $0.object(forKey: name) == nil ? defaultValue : (Raw(rawValue: $0.integer(forKey: name)) ?? defaultValue) },
            write: { store, value in
                if let value { store.set(value.rawValue, forKey: name) } else { store.removeObject(forKey: name) }
            }
        )
    }
}

// MARK: - Change-Guarded UserDefaults Access

public extension UserDefaults {
    /// Reads the typed preference value or its declared default when unset.
    func hcPref<Value>(_ key: PrefKey<Value>) -> Value {
        key.readRaw(self)
    }

    /// Returns whether any value is currently stored or overridden for `key`.
    func hcHasPref<Value>(_ key: PrefKey<Value>) -> Bool {
        object(forKey: key.name) != nil
    }

    /// Writes `value` only when it differs from the current stored value (or when
    /// `UserDefaults.argumentDomain` overrides `key`, so launch arguments cannot hide stale
    /// persisted values). Skipping identical writes avoids redundant
    /// `UserDefaults.didChangeNotification` broadcasts and `cfprefsd` IPC.
    ///
    /// - Returns: `true` if a write occurred; `false` if skipped as unchanged.
    @discardableResult
    func hcSetPref<Value>(_ value: Value, for key: PrefKey<Value>) -> Bool {
        let overridden = volatileDomain(forName: UserDefaults.argumentDomain)[key.name] != nil
        guard overridden || key.readRaw(self) != value else { return false }
        key.writeRaw(self, value)
        return true
    }

    /// Removes `key` only when it is currently present.
    ///
    /// - Returns: `true` if a removal occurred; `false` if the key was already absent.
    @discardableResult
    func hcRemovePref<Value>(_ key: PrefKey<Value>) -> Bool {
        guard object(forKey: key.name) != nil else { return false }
        removeObject(forKey: key.name)
        return true
    }
}
