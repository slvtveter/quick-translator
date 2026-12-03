import Foundation

/// Помнит, какие модели сейчас недоступны (кончился лимит, перегружены), чтобы не тратить
/// на них время при каждом запросе. Общий для перевода и чата: лимиты у модели одни.
public final class ModelCooldown: @unchecked Sendable {
    public static let shared = ModelCooldown()

    private let lock = NSLock()
    private var until: [String: Date] = [:]

    public func isCoolingDown(_ model: String) -> Bool {
        lock.withLock { (until[model] ?? .distantPast) > Date() }
    }

    public func mark(_ model: String, for seconds: TimeInterval) {
        lock.withLock { until[model] = Date().addingTimeInterval(seconds) }
    }

    /// Через сколько секунд освободится первая из моделей.
    public func soonest(of models: [String]) -> TimeInterval {
        lock.withLock {
            models.map { max(0, (until[$0] ?? .distantPast).timeIntervalSinceNow) }.min() ?? 0
        }
    }

    /// Сколько ждать модель после ошибки; nil — ошибка не про доступность модели.
    public static func cooldown(after error: Error) -> TimeInterval? {
        switch error {
        case TranslateError.rateLimited(let retryAfter): return retryAfter
        case TranslateError.http(let code, _) where code == 404 || code == 400: return 6 * 3600
        case TranslateError.http(let code, _) where code >= 500: return 30
        case let error as URLError where error.code == .timedOut: return 30
        default: return nil
        }
    }

    /// «Please retry in 6h58m14.6s.» / «retry in 36.4s» → секунды.
    public static func retryDelay(in message: String) -> TimeInterval? {
        guard let range = message.range(of: #"retry in (\d+h)?(\d+m)?[0-9.]+s"#, options: .regularExpression) else { return nil }
        var text = message[range].dropFirst("retry in ".count)
        var total: TimeInterval = 0
        if let h = text.firstIndex(of: "h") { total += (TimeInterval(text[..<h]) ?? 0) * 3600; text = text[text.index(after: h)...] }
        if let m = text.firstIndex(of: "m") { total += (TimeInterval(text[..<m]) ?? 0) * 60; text = text[text.index(after: m)...] }
        return total + (TimeInterval(text.dropLast()) ?? 0)
    }
}
