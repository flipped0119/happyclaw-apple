import Foundation

/// Shared formatters are protected because this utility is used by UI and background tasks.
public enum LocalDateTimeFormatter {
    private static let storage = Formatters()
    public static func string(from timestamp: String, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        storage.string(from: timestamp, timeZone: timeZone, locale: locale)
    }
    private final class Formatters: @unchecked Sendable {
        let lock = NSLock()
        let fractional = ISO8601DateFormatter()
        let plain = ISO8601DateFormatter()
        let display = DateFormatter()
        init() {
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            plain.formatOptions = [.withInternetDateTime]
        }
        func string(from timestamp: String, timeZone: TimeZone, locale: Locale) -> String {
            lock.lock(); defer { lock.unlock() }
            guard let date = fractional.date(from: timestamp) ?? plain.date(from: timestamp) else { return timestamp }
            display.locale = locale
            display.calendar = Calendar(identifier: .gregorian)
            display.timeZone = timeZone
            display.dateFormat = "yyyy-MM-dd HH:mm"
            return display.string(from: date)
        }
    }
}
