import Foundation

/// Formats server timestamps in the viewer's time zone, preserving unrecognized values.
public enum LocalDateTimeFormatter {
    public static func string(
        from timestamp: String,
        timeZone: TimeZone = .current,
        locale: Locale = .current
    ) -> String {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date: Date
        if let parsed = parser.date(from: timestamp) {
            date = parsed
        } else {
            parser.formatOptions = [.withInternetDateTime]
            guard let parsed = parser.date(from: timestamp) else { return timestamp }
            date = parsed
        }

        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
