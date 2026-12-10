import Foundation
import Testing
import HappyClawCore
import HappyClawKit

@Suite("SessionTimeDisplay and cached feed timestamps (#121)")
struct SessionTimeDisplayTests {
    private static var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        var comps = DateComponents()
        comps.calendar = Self.utcCalendar
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        return comps.date!
    }

    @Test("Formats today as HH:mm, yesterday as 昨天, within 7 days as weekday, earlier as date")
    func timeLabelsByBucket() {
        let cal = Self.utcCalendar
        // 2026-12-09 is Wednesday (周三)
        let now = date(2026, 12, 9, 18, 30)
        let boundaries = SessionTimeDisplay.Boundaries(now: now, calendar: cal)

        let todayTs = date(2026, 12, 9, 9, 5).timeIntervalSince1970
        #expect(SessionTimeDisplay.bucket(timestamp: todayTs, boundaries: boundaries) == .today)
        #expect(SessionTimeDisplay.format(timestamp: todayTs, boundaries: boundaries, calendar: cal) == "09:05")

        let yesterdayTs = date(2026, 12, 8, 23, 59).timeIntervalSince1970
        #expect(SessionTimeDisplay.bucket(timestamp: yesterdayTs, boundaries: boundaries) == .yesterday)
        #expect(SessionTimeDisplay.format(timestamp: yesterdayTs, boundaries: boundaries, calendar: cal) == "昨天")

        // 2026-12-06 is Sunday (周日), 3 days before Dec 9
        let weekTs = date(2026, 12, 6, 12, 0).timeIntervalSince1970
        #expect(SessionTimeDisplay.bucket(timestamp: weekTs, boundaries: boundaries) == .lastSevenDays)
        #expect(SessionTimeDisplay.format(timestamp: weekTs, boundaries: boundaries, calendar: cal) == "周日")

        let earlierSameYearTs = date(2026, 11, 15, 10, 0).timeIntervalSince1970
        #expect(SessionTimeDisplay.bucket(timestamp: earlierSameYearTs, boundaries: boundaries) == .earlier)
        #expect(SessionTimeDisplay.format(timestamp: earlierSameYearTs, boundaries: boundaries, calendar: cal) == "11月15日")

        let previousYearTs = date(2025, 4, 2, 8, 0).timeIntervalSince1970
        #expect(SessionTimeDisplay.bucket(timestamp: previousYearTs, boundaries: boundaries) == .earlier)
        #expect(SessionTimeDisplay.format(timestamp: previousYearTs, boundaries: boundaries, calendar: cal) == "2025/4/2")

        #expect(SessionTimeDisplay.format(timestamp: 0, boundaries: boundaries, calendar: cal) == nil)
    }

    @Test("Relative labels: 刚刚, minutes, hours, 昨天, days, then dates")
    func relativeLabels() {
        let cal = Self.utcCalendar
        let now = date(2026, 12, 9, 18, 30)
        let b = SessionTimeDisplay.Boundaries(now: now, calendar: cal)
        func label(_ d: Date) -> String? {
            SessionTimeDisplay.relativeFormat(timestamp: d.timeIntervalSince1970, boundaries: b, calendar: cal)
        }
        #expect(label(date(2026, 12, 9, 18, 30)) == "刚刚")
        #expect(label(date(2026, 12, 9, 18, 5)) == "25 分钟前")
        #expect(label(date(2026, 12, 9, 9, 0)) == "9 小时前")
        #expect(label(date(2026, 12, 8, 23, 0)) == "昨天")
        #expect(label(date(2026, 12, 6, 12, 0)) == "3 天前")
        #expect(label(date(2026, 11, 15, 10, 0)) == "11月15日")
        #expect(label(date(2025, 4, 2, 8, 0)) == "2025/4/2")
        #expect(SessionTimeDisplay.relativeFormat(timestamp: 0, boundaries: b, calendar: cal) == nil)
    }

    @Test("SessionTimestampCache parses fractional and plain ISO-8601 strings and caches results")
    func timestampCacheParsesBothFormats() {
        let cache = SessionTimestampCache()
        let fractional = cache.parse("2026-12-08T10:20:30.500Z")
        let plain = cache.parse("2026-12-08T10:20:30Z")
        #expect(fractional > plain)
        #expect(abs((fractional - plain) - 0.5) < 0.001)
        #expect(cache.parse("2026-12-08T10:20:30Z") == plain)
        #expect(cache.parse("") == 0)
        #expect(cache.parse("not-a-date") == 0)
    }

    @Test("titleOnlySearch matches session titles only and skips preview/workspace text")
    func titleOnlySearchScope() {
        let ws = WorkspaceGroup(jid: "web:alpha", name: "BackendRepo", folder: "backend")
        let s1 = SessionInfo(
            id: "s1",
            name: "发布计划",
            createdAt: "2026-12-08T10:00:00Z",
            lastActiveAt: "2026-12-08T10:00:00Z",
            lastMessagePreview: "讨论数据库迁移"
        )
        let s2 = SessionInfo(
            id: "s2",
            name: "数据库迁移方案",
            createdAt: "2026-12-08T09:00:00Z",
            lastActiveAt: "2026-12-08T09:00:00Z",
            lastMessagePreview: "已完成"
        )
        let snap = SessionFeed.snapshot(
            workspaces: [ws],
            sessions: [ws.jid: [s1, s2]],
            states: [:],
            scope: .all,
            query: "数据库",
            promotePinned: false,
            titleOnlySearch: true
        )
        #expect(snap.rows.map(\.session.id) == ["s2"])

        let byWorkspaceName = SessionFeed.snapshot(
            workspaces: [ws],
            sessions: [ws.jid: [s1, s2]],
            states: [:],
            scope: .all,
            query: "BackendRepo",
            promotePinned: false,
            titleOnlySearch: true
        )
        #expect(byWorkspaceName.rows.isEmpty)
    }
}
