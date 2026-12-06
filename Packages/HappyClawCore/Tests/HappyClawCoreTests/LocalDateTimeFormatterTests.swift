import Foundation
import Testing
@testable import HappyClawCore

@Suite("Local date and time")
struct LocalDateTimeFormatterTests {
    @Test(arguments: ["2026-12-06T01:00:00.000Z", "2026-12-06T01:00:00Z", "2026-12-06T09:00:00+08:00"])
    func displaysShanghaiTime(timestamp: String) throws {
        let zone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        #expect(LocalDateTimeFormatter.string(from: timestamp, timeZone: zone, locale: Locale(identifier: "zh_CN")) == "2026-12-06 09:00")
    }

    @Test
    func respectsTimeZoneAndDateRollover() throws {
        let zone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let locale = Locale(identifier: "en_US_POSIX")
        #expect(LocalDateTimeFormatter.string(from: "2026-12-06T20:30:00Z", timeZone: zone, locale: locale) == "2026-12-07 04:30")
        #expect(LocalDateTimeFormatter.string(from: "2026-12-06T01:00:00Z", timeZone: TimeZone(secondsFromGMT: 0)!, locale: locale) == "2026-12-06 01:00")
    }

    @Test(arguments: ["invalid", "2026-12-06", ""])
    func preservesUnparseableValues(timestamp: String) {
        #expect(LocalDateTimeFormatter.string(from: timestamp) == timestamp)
    }
}

extension LocalDateTimeFormatterTests {
    @Test("Gregorian years remain stable with Buddhist and Japanese system locales", arguments: ["th_TH@calendar=buddhist", "ja_JP@calendar=japanese"])
    func gregorianCalendar(locale: String) {
        let value = LocalDateTimeFormatter.string(from: "2026-12-06T01:00:00Z", timeZone: TimeZone(secondsFromGMT: 0)!, locale: Locale(identifier: locale))
        #expect(value == "2026-12-06 01:00")
    }
    @Test("Dotted inline identifiers are not treated as workspace files")
    func fileReferencesIgnoreIdentifiers() {
        #expect(WorkspacePath.references(in: "`a.b` `obj.value` `README.md` `src/main.swift`") == ["README.md", "src/main.swift"])
        #expect(WorkspacePath.references(in: "`a.b` `obj.value` `README.md` `src/main.swift`") == ["README.md", "src/main.swift"])
    }
}
