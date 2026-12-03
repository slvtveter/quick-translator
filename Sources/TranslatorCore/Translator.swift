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
                for model in models where !cooldown.isCoolingDown(model) {
                    do {
                        let result = try await GeminiClient(apiKey: key, model: model, timeout: 10)
                            .translate(text, direction: direction)
                        store?.cache(result)
                        return result
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        lastError = error
                        if let seconds = ModelCooldown.cooldown(after: error) {
                            cooldown.mark(model, for: seconds)
                        }
                    }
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
}
