import Foundation

/// Gemini → при сбое повтор → запасной Google Translate. Ответы Gemini кэшируются в базе.
public final class Translator: @unchecked Sendable {
    public var store: WordStore?
    public var model: String
    public var retries: Int
    public var useFallback: Bool
    /// Сколько секунд можно ждать, если Gemini упёрся в лимит. В приложении 0: сразу отвечает Google.
    public var maxRateLimitWait: TimeInterval
    private let keyProvider: () -> String?

    public init(
        store: WordStore?,
        model: String = GeminiClient.defaultModel,
        retries: Int = 1,
        useFallback: Bool = true,
        maxRateLimitWait: TimeInterval = 0,
        keyProvider: @escaping () -> String? = APIKeyStore.load
    ) {
        self.store = store
        self.model = model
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
            let client = GeminiClient(apiKey: key, model: model)
            attempts: for attempt in 0...retries {
                do {
                    let result = try await client.translate(text, direction: direction)
                    store?.cache(result)
                    return result
                } catch {
                    lastError = error
                    guard attempt < retries else { break }
                    switch error {
                    case TranslateError.rateLimited(let delay):
                        guard delay <= maxRateLimitWait else { break attempts }
                        try await Task.sleep(nanoseconds: UInt64((delay + 1) * 1_000_000_000))
                    case TranslateError.http(let code, _) where ![500, 502, 503, 504].contains(code):
                        break attempts
                    default:
                        try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
                    }
                }
            }
        }

        guard useFallback else { throw lastError }
        // Ответ Google не кэшируем: при следующем запросе снова попробуем Gemini.
        var result = try await GoogleFallback().translate(text, direction: direction)
        result.fallbackReason = (lastError as? LocalizedError)?.errorDescription ?? lastError.localizedDescription
        return result
    }
}
