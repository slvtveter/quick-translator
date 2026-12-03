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

    public func translate(_ text: String, direction: Direction) async throws -> TranslationResult {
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
