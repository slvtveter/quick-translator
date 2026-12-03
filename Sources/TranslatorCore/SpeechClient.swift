import CryptoKit
import Foundation

/// Озвучка английского текста голосом Gemini TTS. Готовый WAV кэшируется на диске,
/// поэтому каждое слово запрашивается у API один раз.
public struct SpeechClient: Sendable {
    /// У каждой TTS-модели свой дневной лимит (на бесплатном ключе ~10 запросов в сутки),
    /// поэтому идём по цепочке. Голоса с одинаковым именем во всех моделях одни и те же.
    public static let models = [
        "gemini-3.8-flash-tts",
        "gemini-3.8-flash-lite-tts",
        "gemini-3.1-flash-tts-preview",
        "gemini-2.5-flash-preview-tts",
    ]
    /// Первый — голос по умолчанию.
    public static let voices = ["Aoede", "Puck"]

    public var apiKey: String
    public var voice: String

    public init(apiKey: String, voice: String) {
        self.apiKey = apiKey
        self.voice = voice
    }

    public static var cacheDirectory: URL {
        WordStore.defaultURL.deletingLastPathComponent().appendingPathComponent("audio", isDirectory: true)
    }

    public func audio(for text: String) async throws -> Data {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let file = cacheFile(for: cleaned)
        if let cached = try? Data(contentsOf: file) { return cached }

        var lastError: Error = TranslateError.badResponse("нет доступных моделей озвучки")
        for model in Self.models where !Self.exhausted.isExhausted(model) {
            do {
                let wav = try await request(model: model, text: cleaned)
                try? FileManager.default.createDirectory(at: Self.cacheDirectory, withIntermediateDirectories: true)
                try? wav.write(to: file)
                return wav
            } catch TranslateError.rateLimited(let retryAfter) {
                Self.exhausted.mark(model, for: retryAfter)
                lastError = TranslateError.rateLimited(retryAfter: retryAfter)
            } catch TranslateError.http(let code, let message) where [404, 500, 503].contains(code) {
                lastError = TranslateError.http(code, message)
            }
        }
        throw lastError
    }

    private final class Exhausted: @unchecked Sendable {
        private let lock = NSLock()
        private var until: [String: Date] = [:]
        func isExhausted(_ model: String) -> Bool { lock.withLock { (until[model] ?? .distantPast) > Date() } }
        func mark(_ model: String, for seconds: TimeInterval) { lock.withLock { until[model] = Date().addingTimeInterval(seconds) } }
    }

    private static let exhausted = Exhausted()

    private func request(model: String, text cleaned: String) async throws -> Data {
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        // Только сам текст: инструкции вроде «скажи с британским акцентом» модель зачитывает вслух.
        let body: [String: Any] = [
            "contents": [["parts": [["text": cleaned]]]],
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let message = GeminiClient.errorMessage(from: data)
            if status == 429 {
                throw TranslateError.rateLimited(retryAfter: Self.retryDelay(in: message) ?? 60)
            }
            throw TranslateError.http(status, message)
        }
        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let candidates = json["candidates"] as? [[String: Any]],
            let content = candidates.first?["content"] as? [String: Any],
            let parts = content["parts"] as? [[String: Any]],
            let inline = parts.compactMap({ $0["inlineData"] as? [String: Any] }).first,
            let base64 = inline["data"] as? String,
            let raw = Data(base64Encoded: base64)
        else { throw TranslateError.badResponse("нет аудио в ответе") }

        let mime = (inline["mimeType"] as? String) ?? ""
        return mime.lowercased().contains("wav") ? raw : Self.wavFromPCM(raw, sampleRate: Self.sampleRate(in: mime) ?? 24_000)
    }

    /// «Please retry in 14h5.5s.» / «retry in 36.4s» → секунды.
    static func retryDelay(in message: String) -> TimeInterval? {
        guard let range = message.range(of: #"retry in (\d+h)?(\d+m)?[0-9.]+s"#, options: .regularExpression) else { return nil }
        var text = message[range].dropFirst("retry in ".count)
        var total: TimeInterval = 0
        if let h = text.firstIndex(of: "h") { total += (TimeInterval(text[..<h]) ?? 0) * 3600; text = text[text.index(after: h)...] }
        if let m = text.firstIndex(of: "m") { total += (TimeInterval(text[..<m]) ?? 0) * 60; text = text[text.index(after: m)...] }
        return total + (TimeInterval(text.dropLast()) ?? 0)
    }

    private func cacheFile(for text: String) -> URL {
        let digest = SHA256.hash(data: Data("tts|\(voice)|\(text.lowercased())".utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return Self.cacheDirectory.appendingPathComponent("\(name).wav")
    }

    static func sampleRate(in mime: String) -> Int? {
        guard let range = mime.range(of: #"rate=(\d+)"#, options: .regularExpression) else { return nil }
        return Int(mime[range].dropFirst(5))
    }

    /// Сырой 16-битный моно PCM → WAV с заголовком, чтобы его проиграл AVAudioPlayer.
    static func wavFromPCM(_ pcm: Data, sampleRate: Int) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + pcm.count))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(pcm.count))
        data.append(pcm)
        return data
    }
}
