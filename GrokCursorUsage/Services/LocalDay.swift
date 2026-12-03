import Foundation

/// Day keys for spike alerts. Quota periods reset on the provider's clock;
/// "today" for the spike alert is a calendar day in the user's selected time zone.
enum LocalDay {
    static func dateKey(
        for date: Date,
        timeZone: TimeZone = TimeZonePreference.storedTimeZone()
    ) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: date)
        return keyFormatter(calendar: calendar).string(from: start)
    }

    static func dayLabel(
        for dayKey: String,
        timeZone: TimeZone = TimeZonePreference.storedTimeZone()
    ) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let date = keyFormatter(calendar: calendar).date(from: dayKey) else { return dayKey }
        let label = DateFormatter()
        label.locale = .current
        label.timeZone = timeZone
        label.setLocalizedDateFormatFromTemplate("MMMd")
        return label.string(from: date)
    }

    private static func keyFormatter(calendar: Calendar) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }
}
