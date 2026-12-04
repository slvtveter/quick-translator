import Foundation

/// Кэш → цепочка моделей Gemini на одном ключе → запасной Google Translate.
/// У каждой модели свой бесплатный лимит (в минуту и в сутки), поэтому, когда одна
/// упирается в лимит или перегружена, сразу берём следующую.
public final class Translator: @unchecked Sendable {
    /// Порядок: быстрые и точные первыми, Gemma — с самым большим лимитом — в запасе.
    public static let defaultModels = [
        "gemini-3.5-flash-lite",
        "gemini-3.1-flash-lite",
        "gemini-3-flash-preview",
        "gemma-4-26b-a4b-it",
        "gemma-4-31b-it",
    ]

    /// Сколько ждать одну модель. Под нагрузкой Gemini иногда отвечает за 7–8 с,
    /// поэтому таймаут оставляем запасным, а скорость даёт hedged request (см. `race`).
    public static let modelTimeout: TimeInterval = 10
    /// Через сколько секунд молчания первой модели параллельно запускаем вторую.
    /// Обычный ответ приходит за 1–3 с, так что дублирующий запрос нужен редко и лимиты почти не тратит.
    public static let hedgeDelay: TimeInterval = 3

    /// Открывает соединения с Gemini и Google заранее, чтобы перевод не ждал DNS и TLS.
    /// Имеет смысл после запуска и после сна/смены сети: старые соединения к тому моменту мертвы.
    public static func warmUp() async {
        async let google: Void = GoogleFallback.warmUp()
        var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/")!, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        _ = try? await URLSession.shared.data(for: request)
        await google
    }

    public var store: WordStore?
    public var models: [String]
    public var retries: Int
    public var useFallback: Bool
    /// Сколько секунд можно ждать, если все модели в лимите. В приложении 0: сразу отвечает Google.
    public var maxRateLimitWait: TimeInterval
    private let keyProvider: () -> String?

    public init(
        store: WordStore?,
        models: [String] = Translator.defaultModels,
        retries: Int = 1,
        useFallback: Bool = true,
        maxRateLimitWait: TimeInterval = 0,
        keyProvider: @escaping () -> String? = APIKeyStore.load
    ) {
        self.store = store
        self.models = models
        self.retries = retries
        self.useFallback = useFallback
        self.maxRateLimitWait = maxRateLimitWait
        self.keyProvider = keyProvider
    }

    public func translate(_ input: String) async throws -> TranslationResult {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TranslateError.emptyInput }
        let direction = Direction.detect(text)

        if let cached = store?.cached(text, direction: direction) {
            return cached
        }

        var lastError: Error = TranslateError.noApiKey
        if let key = keyProvider() {
            let cooldown = ModelCooldown.shared
            for round in 0...retries {
                let candidates = models.filter { !cooldown.isCoolingDown($0) }
                let attempt = await race(text, direction: direction, key: key, models: candidates)
                switch attempt {
                case .success(let result):
                    store?.cache(result)
                    return result
                case .failure(let error, let networkDown):
                    lastError = error
                    if Task.isCancelled { throw CancellationError() }
                    // Сеть лежит (таймаут, обрыв, нет DNS): другие модели Gemini на том же хосте
                    // не помогут. Сразу к Google: его ответ обычно уже готов благодаря предпросмотру.
                    if networkDown { break }
                }
                let wait = cooldown.soonest(of: models)
                guard round < retries, wait <= maxRateLimitWait else { break }
                try await Task.sleep(nanoseconds: UInt64((wait + 0.5) * 1_000_000_000))
            }
        }

        guard useFallback else { throw lastError }
        // Ответ Google не кэшируем: при следующем запросе снова попробуем Gemini.
        var result = try await GoogleFallback().translate(text, direction: direction)
        result.fallbackReason = (lastError as? LocalizedError)?.errorDescription ?? lastError.localizedDescription
        return result
    }

    private enum Attempt {
        case success(TranslationResult)
        case failure(Error, networkDown: Bool)
    }

    private enum Outcome: Sendable {
        case result(TranslationResult)
        case failure(String, Error)
        case hedge
    }

    /// Hedged request: запускаем первую модель; если за `hedgeDelay` она не ответила
    /// (перегружена и думает 7–8 с — так бывает регулярно), параллельно запускаем следующую
    /// и берём ответ, который придёт первым. Одновременно — не больше двух запросов.
    /// Если модель сразу вернула ошибку (лимит, 503), следующая стартует без ожидания.
    private func race(_ text: String, direction: Direction, key: String, models: [String]) async -> Attempt {
        guard !models.isEmpty else { return .failure(TranslateError.rateLimited(retryAfter: 0), networkDown: false) }
        let timeout = Self.modelTimeout
        let hedgeDelay = Self.hedgeDelay

        return await withTaskGroup(of: Outcome.self) { group in
            var next = 0
            var inFlight = 0
            var lastError: Error = TranslateError.badResponse("нет моделей")
            var networkDown = false

            func launch() {
                let model = models[next]
                next += 1
                inFlight += 1
                group.addTask {
                    do {
                        let result = try await GeminiClient(apiKey: key, model: model, timeout: timeout)
                            .translate(text, direction: direction)
                        return .result(result)
                    } catch {
                        return .failure(model, error)
                    }
                }
            }
            func armHedge() {
                guard next < models.count else { return }
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(hedgeDelay * 1_000_000_000))
                    return .hedge
                }
            }

            launch()
            armHedge()

            while let outcome = await group.next() {
                switch outcome {
                case .result(let result):
                    group.cancelAll()
                    return .success(result)
                case .hedge:
                    if !Task.isCancelled, !networkDown, inFlight == 1, next < models.count { launch() }
                case .failure(let model, let error):
                    inFlight -= 1
                    if Task.isCancelled { group.cancelAll(); return .failure(CancellationError(), networkDown: false) }
                    lastError = error
                    if let seconds = ModelCooldown.cooldown(after: error) {
                        ModelCooldown.shared.mark(model, for: seconds)
                    }
                    if Self.isNetworkFailure(error) { networkDown = true }
                    if !networkDown, next < models.count {
                        launch()
                        if inFlight == 1 { armHedge() }
                    }
                    if inFlight == 0 {
                        group.cancelAll()
                        return .failure(lastError, networkDown: networkDown)
                    }
                }
            }
            return .failure(lastError, networkDown: networkDown)
        }
    }

    /// Ошибки, после которых нет смысла пробовать другие модели того же хоста.
    static func isNetworkFailure(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
             .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed, .internationalRoamingOff,
             .dataNotAllowed:
            return true
        default:
            return false
        }
    }
}
