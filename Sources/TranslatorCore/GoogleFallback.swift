import Foundation

/// Запасной перевод без ключа: публичный эндпоинт Google Translate.
/// Даёт перевод и варианты, но без примеров и транскрипции.
public struct GoogleFallback: Sendable {
    public init() {}

    /// Без cookies: Google ограничивает частоту по выданной cookie, и общий URLSession.shared
    /// после серии запросов начинал получать 429.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config)
    }()

    private struct Response: Decodable {
        struct Sentence: Decodable { var trans: String? }
        struct Dict: Decodable { var pos: String?; var terms: [String]? }
        var sentences: [Sentence]?
        var dict: [Dict]?
    }

    /// После 429 не дёргаем Google 5 минут: это бесплатный неофициальный эндпоинт.
    private static let backoff = Backoff()

    private final class Backoff: @unchecked Sendable {
        private let lock = NSLock()
        private var until = Date.distantPast
        var isActive: Bool { lock.withLock { Date() < until } }
        func start() { lock.withLock { until = Date().addingTimeInterval(300) } }
    }

    /// Прогрев: открываем TLS-соединение заранее, в той же сессии, через которую потом идут переводы
    /// (у URLSession.shared свой пул соединений, его прогрев этой сессии не помогает).
    public static func warmUp() async {
        var request = URLRequest(url: URL(string: "https://translate.googleapis.com/")!, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        _ = try? await session.data(for: request)
    }

    /// Один и тот же текст запрашивают дважды: быстрый предпросмотр в AppModel и запасной путь
    /// в Translator, если Gemini не ответил. Второй вызов получает уже идущий или готовый запрос,
    /// а не ждёт сеть ещё раз (на плохом Wi-Fi это до 10 с).
    private static let recent = Recent()

    private final class Recent: @unchecked Sendable {
        private let lock = NSLock()
        private var tasks: [String: (task: Task<TranslationResult, Error>, at: Date)] = [:]
        private let ttl: TimeInterval = 60

        func task(for key: String, make: () -> Task<TranslationResult, Error>) -> Task<TranslationResult, Error> {
            lock.withLock {
                let now = Date()
                tasks = tasks.filter { now.timeIntervalSince($0.value.at) < ttl }
                if let entry = tasks[key] { return entry.task }
                let task = make()
                tasks[key] = (task, now)
                return task
            }
        }

        func remove(_ key: String, task: Task<TranslationResult, Error>) {
            lock.withLock { if tasks[key]?.task == task { tasks[key] = nil } }
        }
    }

    public func translate(_ text: String, direction: Direction) async throws -> TranslationResult {
        let key = "\(direction.rawValue)|\(text)"
        let task = Self.recent.task(for: key) {
            Task { try await Self.fetch(text, direction: direction) }
        }
        do {
            return try await task.value
        } catch {
            // Ошибку не запоминаем: следующий вызов пойдёт в сеть заново.
            Self.recent.remove(key, task: task)
            throw error
        }
    }

    private static func fetch(_ text: String, direction: Direction) async throws -> TranslationResult {
        guard !Self.backoff.isActive else { throw TranslateError.http(429, "Google Translate") }
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        components.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: direction == .enToRu ? "en" : "ru"),
            URLQueryItem(name: "tl", value: direction == .enToRu ? "ru" : "en"),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "dt", value: "bd"),
            URLQueryItem(name: "dj", value: "1"),
            URLQueryItem(name: "q", value: text),
        ]
        let request = URLRequest(url: components.url!, timeoutInterval: 10)
        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if status == 429 { Self.backoff.start() }
            throw TranslateError.http(status, "Google Translate")
        }

        let decoded = try JSONDecoder().decode(Response.self, from: data)
        let main = (decoded.sentences ?? []).compactMap(\.trans).joined().trimmingCharacters(in: .whitespaces)
        guard !main.isEmpty else { throw TranslateError.badResponse("пустой перевод") }

        var seen: Set<String> = [main.normalizedKey]
        let alternatives = (decoded.dict ?? [])
            .flatMap { ($0.terms ?? []).prefix(3) }
            .filter { seen.insert($0.normalizedKey).inserted }

        return TranslationResult(
            source: text,
            direction: direction,
            translation: main,
            alternatives: Array(alternatives.prefix(4)),
            partOfSpeech: decoded.dict?.first?.pos,
            provider: "google"
        )
    }
}
