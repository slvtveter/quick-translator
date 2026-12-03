import Foundation

/// Диалог с Gemini о только что переведённом слове. Ответ приходит кусками (SSE-стрим).
public struct ChatClient: Sendable {
    /// Сначала модель поумнее; если она в лимите или перегружена — следующая. У каждой свой лимит.
    public static let defaultModels = [
        "gemini-3-flash-preview",
        "gemini-3.5-flash-lite",
        "gemini-3.1-flash-lite",
        "gemma-4-26b-a4b-it",
        "gemma-4-31b-it",
    ]

    public var apiKey: String
    public var models: [String]
    /// Вызывается, когда модель начала отвечать (для отладки и подписи в интерфейсе).
    public var onModel: (@Sendable (String) -> Void)?

    public init(apiKey: String, models: [String] = ChatClient.defaultModels) {
        self.apiKey = apiKey
        self.models = models
    }

    static func systemPrompt(for word: TranslationResult) -> String {
        var context = "«\(word.source)» (\(word.direction.label)) → «\(word.translation)»"
        if !word.alternatives.isEmpty { context += "; другие варианты: \(word.alternatives.joined(separator: ", "))" }
        if let pos = word.partOfSpeech { context += "; часть речи: \(pos)" }
        if let ipa = word.transcription { context += "; транскрипция: \(ipa)" }
        let examples = word.examples.map { "- \($0.en) — \($0.ru)" }.joined(separator: "\n")

        return """
        Ты — точный и дружелюбный репетитор английского для русскоговорящего ученика (уровень примерно B1). \
        Ученик открыл в словаре: \(context).
        Примеры, которые он уже видел:
        \(examples.isEmpty ? "—" : examples)

        Отвечай на его вопросы про это слово и про английский вообще.
        Правила ответа:
        - Пиши по-русски. Сразу отвечай по существу, без вступлений, без повторения вопроса и без похвалы вопросу.
        - Коротко: обычно 2–6 предложений, не больше 120 слов, если ученик не просит подробнее.
        - Новые английские примеры давай в формате: *English sentence* — перевод. Не повторяй примеры, которые он уже видел.
        - Ключевые английские слова и конструкции выделяй **жирным**.
        - Для перечислений пиши каждую строку с «• ». Без заголовков, таблиц и блоков кода.
        - Если ученик пишет фразу по-английски или просит её проверить — исправь и коротко объясни ошибку.
        - Объясняй разницу между похожими словами через конкретные ситуации, а не общие слова.
        - Если просят упражнение: 3–5 коротких заданий с пропуском «___», каждое решается однозначно \
        (в скобках дай исходную форму слова, если её нужно изменить), а в конце строка «Ответы: …». \
        Перед ответом проверь, что каждое задание действительно решается так, как в ответах.
        - Если не уверен, так и скажи.
        """
    }

    public func stream(_ messages: [ChatMessage], about word: TranslationResult) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var lastError: Error = TranslateError.badResponse("нет моделей")
                let available = models.filter { !ModelCooldown.shared.isCoolingDown($0) }
                for (index, model) in available.enumerated() {
                    let isLast = index == available.count - 1
                    let progress = StreamProgress()
                    do {
                        try await streamOnce(model: model, quickTimeout: !isLast, messages: messages, word: word,
                                             progress: progress, continuation: continuation)
                        continuation.finish()
                        return
                    } catch {
                        lastError = error
                        if let seconds = ModelCooldown.cooldown(after: error) {
                            ModelCooldown.shared.mark(model, for: seconds)
                        }
                        // Переключаемся на следующую модель, только если эта ещё ничего не прислала
                        // и проблема в перегрузке, лимите или долгом молчании.
                        if progress.yielded || isLast || !Self.shouldTryNextModel(after: error) { break }
                    }
                }
                continuation.finish(throwing: lastError)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private final class StreamProgress: @unchecked Sendable {
        var yielded = false
    }

    static func shouldTryNextModel(after error: Error) -> Bool {
        switch error {
        case TranslateError.rateLimited: return true
        case TranslateError.http(let code, _): return code == 400 || code == 404 || code >= 500
        case let urlError as URLError: return urlError.code == .timedOut
        default: return false
        }
    }

    private func streamOnce(
        model: String,
        quickTimeout: Bool,
        messages: [ChatMessage],
        word: TranslationResult,
        progress: StreamProgress,
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async throws {
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):streamGenerateContent?alt=sse")!
        // timeoutInterval — это максимум тишины между пакетами: у первой модели короткий, чтобы быстро уйти на запасную.
        var request = URLRequest(url: url, timeoutInterval: quickTimeout ? 7 : 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": Self.systemPrompt(for: word)]]],
            "contents": messages.map { ["role": $0.role.rawValue, "parts": [["text": $0.text]]] },
            "generationConfig": [
                "temperature": 0.3,
                "maxOutputTokens": 1024,
                "thinkingConfig": ["thinkingLevel": "minimal"],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            let message = GeminiClient.errorMessage(from: data)
            if status == 429 {
                throw TranslateError.rateLimited(retryAfter: ModelCooldown.retryDelay(in: message) ?? 60)
            }
            throw TranslateError.http(status, message)
        }
        onModel?(model)
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = Data(line.dropFirst(5).utf8)
            guard
                let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                let candidates = json["candidates"] as? [[String: Any]],
                let content = candidates.first?["content"] as? [String: Any],
                let parts = content["parts"] as? [[String: Any]]
            else { continue }
            let text = parts
                .filter { ($0["thought"] as? Bool) != true }
                .compactMap { $0["text"] as? String }
                .joined()
            if !text.isEmpty {
                progress.yielded = true
                continuation.yield(text)
            }
        }
    }
}
