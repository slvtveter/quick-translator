import Foundation

public enum Direction: String, Codable, Sendable {
    case enToRu
    case ruToEn

    public var label: String {
        switch self {
        case .enToRu: return "EN → RU"
        case .ruToEn: return "RU → EN"
        }
    }

    public var sourceLanguageName: String { self == .enToRu ? "English" : "Russian" }
    public var targetLanguageName: String { self == .enToRu ? "Russian" : "English" }

    /// Кириллица → переводим на английский, всё остальное → на русский.
    public static func detect(_ text: String) -> Direction {
        var cyrillic = 0
        var latin = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0400...0x04FF: cyrillic += 1
            case 0x41...0x5A, 0x61...0x7A: latin += 1
            default: break
            }
        }
        return cyrillic > latin ? .ruToEn : .enToRu
    }
}

public struct Example: Codable, Hashable, Sendable {
    public var en: String
    public var ru: String

    public init(en: String, ru: String) {
        self.en = en
        self.ru = ru
    }
}

public struct TranslationResult: Codable, Hashable, Sendable {
    public var source: String
    public var direction: Direction
    public var translation: String
    public var alternatives: [String]
    /// IPA английского слова (исходного или перевода).
    public var transcription: String?
    public var partOfSpeech: String?
    /// Исправленное написание, если во вводе была опечатка (recieve → receive).
    public var corrected: String?
    /// Примеры всегда на английском с переводом на русский.
    public var examples: [Example]
    public var provider: String
    /// Какая модель ответила (для провайдера gemini).
    public var model: String?
    /// Почему ответил запасной переводчик, а не Gemini.
    public var fallbackReason: String?

    public init(
        source: String,
        direction: Direction,
        translation: String,
        alternatives: [String] = [],
        transcription: String? = nil,
        partOfSpeech: String? = nil,
        corrected: String? = nil,
        examples: [Example] = [],
        provider: String,
        fallbackReason: String? = nil
    ) {
        self.source = source
        self.direction = direction
        self.translation = translation
        self.alternatives = alternatives
        self.transcription = transcription
        self.partOfSpeech = partOfSpeech
        self.corrected = corrected
        self.examples = examples
        self.provider = provider
        self.fallbackReason = fallbackReason
    }

    /// Английское слово пары: его озвучиваем и показываем транскрипцию.
    public var englishWord: String { direction == .enToRu ? (corrected ?? source) : translation }
}

/// Строка библиотеки: сохранённое слово или запись истории.
public struct SavedWord: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var result: TranslationResult
    public var createdAt: Date
    public var hasChat: Bool = false
    public var isSaved: Bool = false
}

public struct ChatMessage: Codable, Hashable, Sendable, Identifiable {
    public enum Role: String, Codable, Sendable { case user, model }

    public var id: UUID
    public var role: Role
    public var text: String
    public var date: Date

    public init(role: Role, text: String, id: UUID = UUID(), date: Date = Date()) {
        self.id = id
        self.role = role
        self.text = text
        self.date = date
    }
}

public enum TranslateError: LocalizedError {
    case emptyInput
    case noApiKey
    case http(Int, String)
    case rateLimited(retryAfter: TimeInterval)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .emptyInput: return "Пустой ввод"
        case .noApiKey: return "Нет ключа Gemini"
        case .http(let code, let message): return "HTTP \(code): \(message)"
        case .rateLimited: return "Лимит Gemini (бесплатно 15 запросов в минуту)"
        case .badResponse(let message): return "Некорректный ответ: \(message)"
        }
    }
}

public extension String {
    /// Предложение переводим целиком, без примеров и вариантов.
    /// Идиомы вроде «it's raining cats and dogs» (5 слов, без знаков) остаются фразой.
    var looksLikeSentence: Bool {
        let words = split(whereSeparator: \.isWhitespace).count
        let hasPunctuation = contains { ".?!,;:".contains($0) }
        return words >= 7 || (words >= 4 && hasPunctuation)
    }

    var normalizedKey: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
