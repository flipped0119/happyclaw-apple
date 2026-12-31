import Foundation
import Testing
@testable import HappyClawCore

@Suite("PrefKey & Change-Guarded UserDefaults")
struct PrefKeyTests {
    private enum SampleMode: String, Equatable, Sendable {
        case compact, comfortable
    }

    private enum SampleTier: Int, Equatable, Sendable {
        case basic = 1
        case pro = 2
    }

    @Test("All primitive, collection, optional, and RawRepresentable PrefKey codecs round-trip with defaults")
    func codecsAndDefaults() throws {
        let defaults = try #require(TestDefaults.suite(named: "prefkey-codecs-\(UUID().uuidString)"))

        let boolKey = PrefKey<Bool>("k.bool", default: true)
        let intKey = PrefKey<Int>("k.int", default: 42)
        let doubleKey = PrefKey<Double>("k.double", default: 3.5)
        let stringKey = PrefKey<String>("k.string", default: "init")
        let arrayKey = PrefKey<[String]>("k.array", default: ["a"])
        let dataKey = PrefKey<Data>("k.data", default: Data([1, 2]))
        let optBoolKey = PrefKey<Bool?>("k.optBool")
        let optIntKey = PrefKey<Int?>("k.optInt")
        let optDoubleKey = PrefKey<Double?>("k.optDouble")
        let optStringKey = PrefKey<String?>("k.optString")
        let optArrayKey = PrefKey<[String]?>("k.optArray")
        let optDataKey = PrefKey<Data?>("k.optData")
        let enumStringKey = PrefKey<SampleMode>("k.mode", default: .compact)
        let enumIntKey = PrefKey<SampleTier>("k.tier", default: .basic)
        let optEnumStringKey = PrefKey<SampleMode?>.optionalRaw("k.optMode")
        let optEnumIntKey = PrefKey<SampleTier?>.optionalRaw("k.optTier")

        #expect(defaults.hcPref(boolKey) == true)
        #expect(defaults.hcPref(intKey) == 42)
        #expect(defaults.hcPref(doubleKey) == 3.5)
        #expect(defaults.hcPref(stringKey) == "init")
        #expect(defaults.hcPref(arrayKey) == ["a"])
        #expect(defaults.hcPref(dataKey) == Data([1, 2]))
        #expect(defaults.hcPref(optBoolKey) == nil)
        #expect(defaults.hcPref(optIntKey) == nil)
        #expect(defaults.hcPref(optDoubleKey) == nil)
        #expect(defaults.hcPref(optStringKey) == nil)
        #expect(defaults.hcPref(optArrayKey) == nil)
        #expect(defaults.hcPref(optDataKey) == nil)
        #expect(defaults.hcPref(enumStringKey) == .compact)
        #expect(defaults.hcPref(enumIntKey) == .basic)
        #expect(defaults.hcPref(optEnumStringKey) == nil)
        #expect(defaults.hcPref(optEnumIntKey) == nil)

        #expect(defaults.hcSetPref(false, for: boolKey))
        #expect(defaults.hcSetPref(99, for: intKey))
        #expect(defaults.hcSetPref(1.25, for: doubleKey))
        #expect(defaults.hcSetPref("next", for: stringKey))
        #expect(defaults.hcSetPref(["x", "y"], for: arrayKey))
        #expect(defaults.hcSetPref(Data([9]), for: dataKey))
        #expect(defaults.hcSetPref(true, for: optBoolKey))
        #expect(defaults.hcSetPref(7, for: optIntKey))
        #expect(defaults.hcSetPref(9.5, for: optDoubleKey))
        #expect(defaults.hcSetPref("hi", for: optStringKey))
        #expect(defaults.hcSetPref(["z"], for: optArrayKey))
        #expect(defaults.hcSetPref(Data([4, 5]), for: optDataKey))
        #expect(defaults.hcSetPref(.comfortable, for: enumStringKey))
        #expect(defaults.hcSetPref(.pro, for: enumIntKey))
        #expect(defaults.hcSetPref(.comfortable, for: optEnumStringKey))
        #expect(defaults.hcSetPref(.pro, for: optEnumIntKey))

        #expect(defaults.hcPref(boolKey) == false)
        #expect(defaults.hcPref(intKey) == 99)
        #expect(defaults.hcPref(doubleKey) == 1.25)
        #expect(defaults.hcPref(stringKey) == "next")
        #expect(defaults.hcPref(arrayKey) == ["x", "y"])
        #expect(defaults.hcPref(dataKey) == Data([9]))
        #expect(defaults.hcPref(optBoolKey) == true)
        #expect(defaults.hcPref(optIntKey) == 7)
        #expect(defaults.hcPref(optDoubleKey) == 9.5)
        #expect(defaults.hcPref(optStringKey) == "hi")
        #expect(defaults.hcPref(optArrayKey) == ["z"])
        #expect(defaults.hcPref(optDataKey) == Data([4, 5]))
        #expect(defaults.hcPref(enumStringKey) == .comfortable)
        #expect(defaults.hcPref(enumIntKey) == .pro)
        #expect(defaults.hcPref(optEnumStringKey) == .comfortable)
        #expect(defaults.hcPref(optEnumIntKey) == .pro)

        // Setting optional key to nil removes it cleanly
        #expect(defaults.hcSetPref(nil, for: optStringKey))
        #expect(!defaults.hcHasPref(optStringKey))
        #expect(!defaults.hcSetPref(nil, for: optStringKey))
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    @Test("Change-guarded writes suppress redundant writes and didChangeNotification broadcasts")
    func changeGuardedWritesSuppressRedundantNotifications() throws {
        let defaults = try #require(TestDefaults.suite(named: "prefkey-guard-\(UUID().uuidString)"))
        let key = PrefKey<String>("k.guarded", default: "default")

        // Writing the default value when unset is a no-op
        #expect(!defaults.hcSetPref("default", for: key))
        #expect(!defaults.hcHasPref(key))

        let counter = AtomicCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            counter.increment()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // First real change writes and emits notification
        #expect(defaults.hcSetPref("alpha", for: key))
        let countAfterFirst = counter.value
        #expect(countAfterFirst >= 1)

        // Repeating the identical value skips the write and emits zero notifications
        #expect(!defaults.hcSetPref("alpha", for: key))
        let countAfterDuplicate = counter.value
        #expect(countAfterDuplicate == countAfterFirst)

        // Removing an existing key succeeds once, second remove is a no-op
        #expect(defaults.hcRemovePref(key))
        #expect(!defaults.hcHasPref(key))
        #expect(!defaults.hcRemovePref(key))
    }

    @Test("PersistenceDefaultsKeys typed keys match legacy storage key names")
    func persistenceDefaultsKeysTypedAccess() throws {
        let defaults = try #require(TestDefaults.suite(named: "prefkey-persistence-\(UUID().uuidString)"))
        #expect(PersistenceDefaultsKeys.hapticsEnabled.name == "happyclaw.ios.haptics_enabled.v1")
        #expect(PersistenceDefaultsKeys.bookmarkDeletionsPref.name == PersistenceDefaultsKeys.bookmarkDeletions)
        #expect(PersistenceDefaultsKeys.draftDeletionsPref.name == PersistenceDefaultsKeys.draftDeletions)

        #expect(defaults.hcPref(PersistenceDefaultsKeys.hapticsEnabled) == true)
        #expect(defaults.hcSetPref(false, for: PersistenceDefaultsKeys.hapticsEnabled))
        #expect(defaults.hcPref(PersistenceDefaultsKeys.hapticsEnabled) == false)

        let deletions = ["https://example.com": 1_700_000_000.0]
        #expect(defaults.hcSetPref(deletions, for: PersistenceDefaultsKeys.bookmarkDeletionsPref))
        #expect(!defaults.hcSetPref(deletions, for: PersistenceDefaultsKeys.bookmarkDeletionsPref))
        #expect(defaults.hcPref(PersistenceDefaultsKeys.bookmarkDeletionsPref) == deletions)
    }
}
