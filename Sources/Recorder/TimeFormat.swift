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
}
