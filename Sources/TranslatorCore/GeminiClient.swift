import Foundation

public struct GeminiClient: Sendable {
    public static let defaultModel = "gemini-3.5-flash-lite"

    public var model: String
    public var apiKey: String
    public var timeout: TimeInterval

    public init(apiKey: String, model: String = GeminiClient.defaultModel, timeout: TimeInterval = 15) {
        self.apiKey = apiKey
        self.model = model
        self.timeout = timeout
    }

    static let systemPrompt = """
    You are a precise English–Russian dictionary for a Russian speaker who is learning English.
    You receive the translation direction, the input type (word/phrase or sentence) and the input. \
    Answer strictly in the JSON schema.

    Rules:
    - corrected: if the input has a spelling mistake, the correctly spelled input; otherwise an empty string.
    - translation: the single most common, natural translation into the target language. \
    For a single word give 1–3 words, lowercase unless it is a proper noun. \
    If the input has a typo, translate the intended word. \
    If the input is slang or colloquial speech, translate the meaning it has in modern informal speech first \
    (with a colloquial equivalent in the target language when one exists), not a literal translation. \
    For a sentence translate the whole sentence naturally.
    - alternatives: up to 4 other common translations (different meanings or synonyms), \
    no duplicates of the main translation. Empty for type "sentence".
    - transcription: British IPA in slashes of the English side (the input if it is English, \
    otherwise the main English translation), e.g. /ˈbɒðə/. Empty for type "sentence".
    - part_of_speech: the part of speech in Russian (e.g. «глагол», «существительное», «фразовый глагол»). \
    Empty for type "sentence".
    - examples: exactly 3 short natural English sentences (max 14 words each) that use the English word \
    in typical contexts and collocations, each with an accurate Russian translation. \
    Always give 3 examples for type "word/phrase", including idioms and set expressions. \
    If the word has several meanings, show different meanings. For type "sentence" return an empty list.
    """

    static let responseSchema: [String: Any] = [
        "type": "OBJECT",
        "properties": [
            "translation": ["type": "STRING"],
            "alternatives": ["type": "ARRAY", "items": ["type": "STRING"]],
            "transcription": ["type": "STRING"],
            "part_of_speech": ["type": "STRING"],
            "corrected": ["type": "STRING"],
            "examples": [
                "type": "ARRAY",
                "items": [
                    "type": "OBJECT",
                    "properties": [
                        "en": ["type": "STRING"],
                        "ru": ["type": "STRING"],
                    ],
                    "required": ["en", "ru"],
                ],
            ],
        ],
        "required": ["corrected", "translation", "alternatives", "transcription", "part_of_speech", "examples"],
        "propertyOrdering": ["corrected", "translation", "alternatives", "transcription", "part_of_speech", "examples"],
    ]

    private struct Payload: Decodable {
        var translation: String
        var alternatives: [String]?
        var transcription: String?
        var part_of_speech: String?
        var corrected: String?
        var examples: [Example]?
    }

    public func translate(_ text: String, direction: Direction) async throws -> TranslationResult {
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let kind = text.looksLikeSentence ? "sentence" : "word/phrase"
        let userText = "Direction: \(direction.sourceLanguageName) → \(direction.targetLanguageName)\nType: \(kind)\nInput: \(text)"
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": Self.systemPrompt]]],
            "contents": [["role": "user", "parts": [["text": userText]]]],
            "generationConfig": [
                "temperature": 0.2,
                "responseMimeType": "application/json",
                "responseSchema": Self.responseSchema,
                "thinkingConfig": ["thinkingLevel": "minimal"],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let message = Self.errorMessage(from: data)
            if status == 429 {
                throw TranslateError.rateLimited(retryAfter: Self.retryDelay(in: message) ?? 30)
            }
            throw TranslateError.http(status, message)
        }

        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let candidates = json["candidates"] as? [[String: Any]],
            let content = candidates.first?["content"] as? [String: Any],
            let parts = content["parts"] as? [[String: Any]]
        else {
            throw TranslateError.badResponse(String(decoding: data.prefix(300), as: UTF8.self))
        }
        let raw = parts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined()
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: Data(raw.utf8))
        } catch {
            throw TranslateError.badResponse(String(raw.prefix(300)))
        }

        let main = payload.translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !main.isEmpty else { throw TranslateError.badResponse("пустой перевод") }
        var seen: Set<String> = [main.normalizedKey]
        let alternatives = (payload.alternatives ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.normalizedKey).inserted }
        let examples = (payload.examples ?? [])
            .map { Example(en: $0.en.trimmingCharacters(in: .whitespaces), ru: $0.ru.trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.en.isEmpty && !$0.ru.isEmpty }

        return TranslationResult(
            source: text,
            direction: direction,
            translation: main,
            alternatives: Array(alternatives.prefix(4)),
            transcription: payload.transcription.flatMap { $0.isEmpty ? nil : $0 },
            partOfSpeech: payload.part_of_speech.flatMap { $0.isEmpty ? nil : $0 },
            corrected: payload.corrected.flatMap { c in
                let value = c.trimmingCharacters(in: .whitespaces)
                return value.isEmpty || value.normalizedKey == text.normalizedKey ? nil : value
            },
            examples: Array(examples.prefix(3)),
            provider: "gemini"
        )
    }

    /// Из текста «Please retry in 36.39s.» достаём число секунд.
    static func retryDelay(in message: String) -> TimeInterval? {
        guard let range = message.range(of: #"retry in ([0-9.]+)s"#, options: .regularExpression) else { return nil }
        let number = message[range].dropFirst("retry in ".count).dropLast()
        return TimeInterval(number)
    }

    static func errorMessage(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = json["error"] as? [String: Any],
           let message = error["message"] as? String {
            return message
        }
        return String(decoding: data.prefix(200), as: UTF8.self)
    }
}
