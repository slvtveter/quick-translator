import AVFoundation
import Foundation
import TranslatorCore

// Использование:
//   qt-check word <текст>   — перевести одно слово и показать результат
//   qt-check store          — проверить сохранение/поиск/удаление в SQLite (временная база)
//   qt-check fallback       — проверить запасной Google Translate
//   qt-check bench [N]      — прогнать 100 слов через Gemini, отчёт в reports/
//   qt-check tricky         — каверзные слова (омонимы, опечатки, сленг, идиомы), отчёт в reports/
//   qt-check chat <слово> :: <вопрос> :: <вопрос> — диалог о слове
//   qt-check tts <текст>    — озвучка Gemini TTS

let args = Array(CommandLine.arguments.dropFirst())

func printResult(_ r: TranslationResult) {
    print("[\(r.model ?? r.provider)] \(r.direction.label)  \(r.source) → \(r.translation)")
    if let c = r.corrected { print("  исправлено: \(c)") }
    if let t = r.transcription { print("  транскрипция: \(t)") }
    if let p = r.partOfSpeech { print("  часть речи: \(p)") }
    if !r.alternatives.isEmpty { print("  варианты: \(r.alternatives.joined(separator: ", "))") }
    for e in r.examples { print("  • \(e.en)\n    \(e.ru)") }
}

func hasCyrillic(_ s: String) -> Bool { s.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) } }
func hasLatin(_ s: String) -> Bool { s.unicodeScalars.contains { (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value) } }

struct Outcome {
    let testCase: Case
    let result: TranslationResult?
    let error: String?
    let seconds: Double
    var failures: [String] = []
    var warnings: [String] = []
}

func evaluate(_ c: Case, _ result: TranslationResult?, _ error: String?, _ seconds: Double) -> Outcome {
    var o = Outcome(testCase: c, result: result, error: error, seconds: seconds)
    guard let r = result else {
        o.failures.append("ошибка: \(error ?? "?")")
        return o
    }
    let expectedDirection = Direction.detect(c.input)
    if r.direction != expectedDirection { o.failures.append("неверное направление") }
    if r.provider != "gemini" { o.failures.append("ответил не Gemini (\(r.provider))") }

    let targetOK = r.direction == .enToRu ? hasCyrillic(r.translation) : hasLatin(r.translation) && !hasCyrillic(r.translation)
    if !targetOK { o.failures.append("перевод не на том языке: \(r.translation)") }

    let pool = ([r.translation] + r.alternatives).map { $0.lowercased() }
    let meaningOK = c.expected.contains { exp in pool.contains { $0.contains(exp.lowercased()) } }
    if !meaningOK { o.failures.append("нет ожидаемого значения (\(c.expected.joined(separator: "/")))") }

    if !(2...3).contains(r.examples.count) { o.failures.append("примеров: \(r.examples.count)") }
    for e in r.examples {
        if !hasLatin(e.en) || hasCyrillic(e.en) { o.failures.append("пример не на английском: \(e.en)") }
        if !hasCyrillic(e.ru) { o.failures.append("перевод примера не на русском: \(e.ru)") }
    }

    let englishForms = (r.direction == .enToRu ? [r.source] : [r.translation] + r.alternatives)
        .map { $0.lowercased() }
    let stems = englishForms.compactMap { form -> String? in
        guard let first = form.split(separator: " ").first else { return nil }
        return String(first.prefix(max(3, min(first.count - 1, 5))))
    }
    for e in r.examples where !stems.contains(where: { e.en.lowercased().contains($0) }) {
        o.warnings.append("в примере не найдено слово: \(e.en)")
    }
    if r.transcription == nil { o.warnings.append("нет транскрипции") }
    return o
}

/// Бесплатный тариф Gemini: 15 запросов в минуту. Запускаем не чаще раза в 4.3 с.
actor Pacer {
    private var next = Date.distantPast
    let interval: TimeInterval
    init(interval: TimeInterval) { self.interval = interval }
    func wait() async {
        let now = Date()
        let start = max(now, next)
        next = start.addingTimeInterval(interval)
        let delay = start.timeIntervalSince(now)
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
    }
}

func bench(limit: Int, only: Set<String> = []) async throws {
    let all = englishCases + russianCases
    let cases = only.isEmpty ? Array(all.prefix(limit)) : all.filter { only.contains($0.input) }
    let translator = Translator(store: nil, retries: 3, useFallback: false, maxRateLimitWait: 65)
    let concurrency = 3
    let pace = Double(ProcessInfo.processInfo.environment["QT_PACE"] ?? "") ?? 4.3
    let pacer = Pacer(interval: pace)
    var outcomes: [Int: Outcome] = [:]
    let started = Date()

    try await withThrowingTaskGroup(of: (Int, Outcome).self) { group in
        var next = 0
        func addNext() {
            guard next < cases.count else { return }
            let index = next
            let c = cases[index]
            next += 1
            group.addTask {
                await pacer.wait()
                let t0 = Date()
                do {
                    let r = try await translator.translate(c.input)
                    return (index, evaluate(c, r, nil, Date().timeIntervalSince(t0)))
                } catch {
                    return (index, evaluate(c, nil, error.localizedDescription, Date().timeIntervalSince(t0)))
                }
            }
        }
        for _ in 0..<concurrency { addNext() }
        while let (index, outcome) = try await group.next() {
            outcomes[index] = outcome
            let mark = outcome.failures.isEmpty ? "OK  " : "FAIL"
            let line = outcome.result.map { "\($0.source) → \($0.translation)  [\($0.model ?? $0.provider)]" } ?? outcome.testCase.input
            print(String(format: "%@ %5.2fs  %@", mark, outcome.seconds, line))
            for f in outcome.failures { print("       ✗ \(f)") }
            addNext()
        }
    }

    let ordered = (0..<cases.count).compactMap { outcomes[$0] }
    let passed = ordered.filter { $0.failures.isEmpty }
    let times = ordered.map(\.seconds).sorted()
    let median = times.isEmpty ? 0 : times[times.count / 2]
    let p90 = times.isEmpty ? 0 : times[min(times.count - 1, Int(Double(times.count) * 0.9))]
    let examplesTotal = ordered.compactMap { $0.result?.examples.count }.reduce(0, +)
    let warnings = ordered.flatMap(\.warnings)
    let byModel = Dictionary(grouping: ordered.compactMap { $0.result?.model ?? $0.result?.provider }, by: { $0 })
        .map { "\($0.key): \($0.value.count)" }.sorted().joined(separator: ", ")
    let wall = Date().timeIntervalSince(started)

    var report = "# Проверка QuickTranslate — \(ISO8601DateFormatter().string(from: started))\n\n"
    report += "Модели: \(byModel). Всего заняло \(Int(wall / 60)) мин \(Int(wall) % 60) с. Слов: \(ordered.count). Прошло: \(passed.count). "
    report += String(format: "Медиана ответа: %.2f с, 90-й перцентиль: %.2f с. Примеров всего: %d. Предупреждений: %d.\n\n", median, p90, examplesTotal, warnings.count)
    for o in ordered {
        let status = o.failures.isEmpty ? "✅" : "❌"
        guard let r = o.result else {
            report += "## \(status) \(o.testCase.input)\n\nОшибка: \(o.error ?? "?")\n\n"
            continue
        }
        report += "## \(status) \(r.source) → \(r.translation)\n\n"
        report += "\(r.model ?? r.provider) · \(r.direction.label) · \(r.transcription ?? "—") · \(r.partOfSpeech ?? "—") · \(String(format: "%.2f", o.seconds)) с\n\n"
        if !r.alternatives.isEmpty { report += "Варианты: \(r.alternatives.joined(separator: ", "))\n\n" }
        for e in r.examples { report += "- \(e.en) — \(e.ru)\n" }
        for f in o.failures { report += "- ✗ \(f)\n" }
        for w in o.warnings { report += "- ⚠︎ \(w)\n" }
        report += "\n"
    }

    let reportsDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("reports")
    try FileManager.default.createDirectory(at: reportsDir, withIntermediateDirectories: true)
    let reportURL = reportsDir.appendingPathComponent(only.isEmpty ? "check-100.md" : "check-selected.md")
    try report.write(to: reportURL, atomically: true, encoding: .utf8)

    print("\nМодели: \(byModel). Всего: \(Int(wall / 60)) мин \(Int(wall) % 60) с")
    print("Итог: \(passed.count)/\(ordered.count) прошли, медиана \(String(format: "%.2f", median)) с, p90 \(String(format: "%.2f", p90)) с, примеров \(examplesTotal), предупреждений \(warnings.count)")
    for w in Set(warnings).sorted() { print("  ⚠︎ \(w)") }
    print("Отчёт: \(reportURL.path)")
    if passed.count != ordered.count { exit(1) }
}

/// Каверзные случаи: многозначность, омонимы, опечатки, сленг, идиомы, имена, предложения.
let trickyInputs = [
    "bank", "set", "right", "fine", "bat", "ghosting", "recieve", "definately", "I'm fed up",
    "it's raining cats and dogs", "hello world", "New York", "API", "42", "a", "cringe",
    "замок", "лук", "коса", "сорян", "кринж", "по ходу", "чё как", "Москва", "ну такое",
    "давай созвонимся завтра вечером, если получится", "выгорание", "душнила",
    "Could you please send me the invoice by Friday?", "tbh",
]

func tricky() async throws {
    let translator = Translator(store: nil, retries: 3, useFallback: false, maxRateLimitWait: 65)
    let pacer = Pacer(interval: 4.3)
    var report = "# Каверзные слова — \(ISO8601DateFormatter().string(from: Date()))\n\n"
    for input in trickyInputs {
        await pacer.wait()
        let t0 = Date()
        do {
            let r = try await translator.translate(input)
            let line = String(format: "%.2fс", Date().timeIntervalSince(t0))
            print("\(input) → \(r.translation) | \(r.alternatives.joined(separator: ", ")) | \(r.transcription ?? "—") | \(r.partOfSpeech ?? "—") | примеров \(r.examples.count) | \(line)")
            report += "## \(input) → \(r.translation)\n\n\(r.direction.label) · \(r.transcription ?? "—") · \(r.partOfSpeech ?? "—") · \(line)\n\n"
            if !r.alternatives.isEmpty { report += "Варианты: \(r.alternatives.joined(separator: ", "))\n\n" }
            for e in r.examples { report += "- \(e.en) — \(e.ru)\n" }
            report += "\n"
        } catch {
            print("\(input) → ОШИБКА \(error.localizedDescription)")
            report += "## \(input) → ошибка\n\n\(error.localizedDescription)\n\n"
        }
    }
    let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("reports")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try report.write(to: dir.appendingPathComponent("tricky.md"), atomically: true, encoding: .utf8)
}

func checkStore() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("qt-check-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let store = try WordStore(url: url)
    let a = TranslationResult(source: "Bother", direction: .enToRu, translation: "беспокоить",
                              examples: [Example(en: "Sorry to bother you.", ru: "Извините за беспокойство.")], provider: "gemini")
    let b = TranslationResult(source: "кот", direction: .ruToEn, translation: "cat", provider: "gemini")
    let idA = try store.save(a)
    try store.save(b)
    let idA2 = try store.save(a)
    precondition(idA == idA2, "повторное сохранение должно обновлять запись, а не дублировать")
    let all = try store.all()
    precondition(all.count == 2, "ожидалось 2 слова")
    precondition(store.isSaved(TranslationResult(source: "  bother ", direction: .enToRu, translation: "", provider: "x")), "поиск без учёта регистра/пробелов")
    let byTranslation = try store.all(search: "беспок").map(\.result.source)
    precondition(byTranslation == ["Bother"], "поиск по переводу")
    let bySource = try store.all(search: "bot")
    precondition(bySource.first?.result.examples.count == 1, "примеры сохраняются")
    try store.delete(id: idA)
    let afterDelete = try store.all().map(\.result.source)
    precondition(afterDelete == ["кот"], "удаление")
    store.recordHistory(b)
    store.recordHistory(a)
    store.recordHistory(b)
    let history = try store.history()
    precondition(history.map(\.result.source) == ["кот", "Bother"], "история: без дублей, последнее сверху")
    precondition(history[0].isSaved && !history[1].isSaved, "история знает, что сохранено")
    let chat = [ChatMessage(role: .user, text: "как использовать?"), ChatMessage(role: .model, text: "**cat** — кот")]
    store.saveChat(chat, for: b)
    precondition(store.chat(for: b) == chat, "диалог сохраняется целиком")
    let withChat = try store.history()
    precondition(withChat.first?.hasChat == true, "история знает про диалог")
    store.saveChat([], for: b)
    precondition(store.chat(for: b).isEmpty, "пустой диалог удаляет запись")
    try store.deleteHistory(id: history[1].id)
    let afterHistoryDelete = try store.history()
    precondition(afterHistoryDelete.count == 1, "удаление из истории")
    store.cache(b)
    precondition(store.cached("КОТ", direction: .ruToEn)?.translation == "cat", "кэш")
    precondition(Direction.detect("hello") == .enToRu && Direction.detect("привет") == .ruToEn && Direction.detect("API запрос") == .ruToEn, "определение языка")
    print("store: OK (сохранение, обновление без дублей, поиск, удаление, история, диалоги, кэш, определение языка)")
}

switch args.first {
case "word":
    let text = args.dropFirst().joined(separator: " ")
    let t0 = Date()
    let models = ProcessInfo.processInfo.environment["QT_MODEL"].map { [$0] } ?? Translator.defaultModels
    let r = try await Translator(store: nil, models: models, useFallback: false).translate(text)
    printResult(r)
    print(String(format: "время: %.2f с", Date().timeIntervalSince(t0)))
case "store":
    try checkStore()
case "fallback":
    for text in ["bother", "кот"] {
        printResult(try await GoogleFallback().translate(text, direction: Direction.detect(text)))
    }
    let offline = Translator(store: nil, keyProvider: { nil })
    let r = try await offline.translate("weather")
    precondition(r.provider == "google" && hasCyrillic(r.translation), "без ключа должен сработать запасной перевод")
    print("fallback: OK (без ключа → Google: weather → \(r.translation))")
    // Повторный запрос того же текста (предпросмотр + запасной путь) не должен идти в сеть.
    let t1 = Date()
    let again = try await offline.translate("weather")
    let repeatTime = Date().timeIntervalSince(t1)
    precondition(again.translation == r.translation && repeatTime < 0.05, "повтор должен браться из идущего/готового запроса")
    print(String(format: "fallback dedupe: OK (повтор за %.0f мс)", repeatTime * 1000))
case "chat":
    let parts = args.dropFirst().joined(separator: " ").components(separatedBy: "::").map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count >= 2, let key = APIKeyStore.load() else { print("usage: qt-check chat <слово> :: <вопрос>"); exit(2) }
    let word = try await Translator(store: nil, useFallback: false).translate(parts[0])
    printResult(word)
    let models = ProcessInfo.processInfo.environment["QT_CHAT_MODEL"].map { [$0] } ?? ChatClient.defaultModels
    let model = models.joined(separator: "→")
    var client = ChatClient(apiKey: key, models: models)
    client.onModel = { print("  (отвечает \($0))") }
    var messages: [ChatMessage] = []
    for question in parts.dropFirst() {
        messages.append(ChatMessage(role: .user, text: question))
        print("\n> \(question)")
        let t0 = Date()
        var first: TimeInterval?
        var answer = ""
        for try await chunk in client.stream(messages, about: word) {
            if first == nil { first = Date().timeIntervalSince(t0) }
            answer += chunk
        }
        print(answer)
        print(String(format: "[%@] первый кусок %.2f с, весь ответ %.2f с, слов %d", model, first ?? 0, Date().timeIntervalSince(t0), answer.split(separator: " ").count))
        messages.append(ChatMessage(role: .model, text: answer))
    }
case "tts":
    guard let key = APIKeyStore.load() else { exit(2) }
    let text = args.dropFirst().joined(separator: " ")
    let t0 = Date()
    let data = try await SpeechClient(apiKey: key, voice: ProcessInfo.processInfo.environment["QT_VOICE"] ?? SpeechClient.voices[0]).audio(for: text)
    let player = try AVAudioPlayer(data: data)
    print(String(format: "tts: %@ → %d байт, длительность %.2f с, получено за %.2f с", text, data.count, player.duration, Date().timeIntervalSince(t0)))
case "tricky":
    try await tricky()
case "bench":
    if args.count > 1, Int(args[1]) == nil {
        try await bench(limit: 100, only: Set(args.dropFirst().joined(separator: " ").components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }))
    } else {
        try await bench(limit: args.count > 1 ? Int(args[1]) ?? 100 : 100)
    }
default:
    print("usage: qt-check word <текст> | store | fallback | bench [N] | tricky | chat <слово> :: <вопрос> | tts <текст>")
}
