import Foundation

/// Shared formatters are protected because this utility is used by UI and background tasks.
public enum LocalDateTimeFormatter {
    private static let lock = NSLock()
    private nonisolated(unsafe) static let display = DateFormatter()

    public static func string(from timestamp: String, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        guard let date = HCISO8601.date(from: timestamp) else { return timestamp }
        return lock.withLock {
            display.locale = locale
            display.calendar = Calendar(identifier: .gregorian)
            display.timeZone = timeZone
            display.dateFormat = "yyyy-MM-dd HH:mm"
            return display.string(from: date)
        }
    }
}
