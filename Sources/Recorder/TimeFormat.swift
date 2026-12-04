import Foundation

/// Общие хелперы форматирования времени.
enum TimeFormat {
    /// Часовой стиль для таймера записи и плеера: `mm:ss` (или `h:mm:ss`).
    /// Используется и в карточке статуса (`AppState.elapsedString`), и в мини-плеере —
    /// чтобы формат не дублировался.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%02d:%02d", minutes, secs)
    }

    // Cached: DateFormatter init (locale/ICU setup) is expensive enough to be
    // visible when many list rows materialize during a fast scroll.
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.dateFormat = "MMM d, yyyy, HH:mm"
        return formatter
    }()

    /// "Nov 27, 2026, 09:00": a recording's row, the heading of "Copy text" and of `Meetings`.
    static func dateString(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }

    /// "1 h 05 min", "45 min 10 s", "48 s".
    static func durationString(_ duration: TimeInterval) -> String {
        let total = Int(duration.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 { return String(format: "%d h %02d min", hours, minutes) }
        if minutes > 0 { return String(format: "%d min %02d s", minutes, seconds) }
        return String(format: "%d s", seconds)
    }
}
