import AppKit
import AVFoundation
import ServiceManagement
import TranslatorCore

@MainActor
final class AppModel: ObservableObject {
    enum Screen { case translate, library, settings }
    enum LibraryTab: String, CaseIterable { case recent = "Недавние", saved = "Сохранённые" }
    enum ContentTab { case examples, chat }
    enum Phase: Equatable {
        case idle
        case loading
        case result(TranslationResult)
        case error(String)
    }

    // MARK: Перевод
    @Published var screen: Screen = .translate
    @Published var input = ""
    @Published var phase: Phase = .idle
    @Published var isSaved = false
    @Published var toast: String?
    /// Показан быстрый перевод Google, полный ответ Gemini ещё грузится.
    @Published private(set) var refiningText: String?
    var isRefining: Bool { refiningText != nil }

    // MARK: Библиотека
    @Published var libraryTab: LibraryTab = .recent
    @Published var libraryItems: [SavedWord] = []
    @Published var librarySearch = "" { didSet { reloadLibrary() } }
    @Published var hideTranslations = false
    @Published var revealed: Set<Int64> = []
    @Published var hoveredWord: Int64?

    // MARK: Диалог о слове
    @Published var contentTab: ContentTab = .examples
    @Published var chat: [ChatMessage] = []
    @Published var chatInput = ""
    @Published var isStreaming = false
    @Published var chatError: String?

    // MARK: Озвучка
    @Published var speechLoading: String?
    @Published var speechPlaying: String?
    /// Сохранённый голос мог быть из старого списка — тогда берём голос по умолчанию.
    @Published var voice: String = UserDefaults.standard.string(forKey: "voice")
        .flatMap { SpeechClient.voices.contains($0) ? $0 : nil } ?? SpeechClient.voices[0] {
        didSet { UserDefaults.standard.set(voice, forKey: "voice") }
    }

    // MARK: Настройки
    @Published var apiKeyDraft = ""
    @Published var hasApiKey = false
    @Published var hotkeyTrusted = false
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    /// Меняется при каждом показе окна: вьюха ставит фокус и выделяет текст.
    @Published var focusToken = 0

    var hide: () -> Void = {}

    let store: WordStore?
    let translator: Translator
    private var apiKey: String?
    private var translateTask: Task<Void, Never>?
    private var chatTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var pendingHistory: TranslationResult?
    private var pendingSave = false
    private var chatWordKey: String?
    private var lastPasteboardChange = NSPasteboard.general.changeCount
    private var lastTranslated = ""
    private var player: AVAudioPlayer?

    init() {
        let store = try? WordStore()
        self.store = store
        self.translator = Translator(store: store)
        apiKey = APIKeyStore.load()
        hasApiKey = apiKey != nil
    }

    var currentResult: TranslationResult? {
        if case .result(let r) = phase { return r }
        return nil
    }

    private func key(_ r: TranslationResult) -> String { r.direction.rawValue + "|" + r.source.normalizedKey }

    private func isCurrent(_ text: String) -> Bool {
        text == input.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Показ окна

    /// Приоритет: выделенный текст в другом приложении, затем свежескопированный.
    func willShow(selection: String? = nil) {
        screen = .translate
        let pasteboard = NSPasteboard.general
        if let selection {
            lastPasteboardChange = pasteboard.changeCount
            if selection != input {
                input = selection
                translateNow()
            }
        } else if pasteboard.changeCount != lastPasteboardChange {
            lastPasteboardChange = pasteboard.changeCount
            if let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty, text.count <= 200, text != input {
                input = text
                translateNow()
            }
        }
        focusToken += 1
    }

    func didHide() {
        commitHistoryNow()
    }

    // MARK: - Перевод

    func inputChanged() {
        translateTask?.cancel()
        pendingSave = false
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            cancelPendingHistory()
            phase = .idle
            lastTranslated = ""
            return
        }
        guard text != lastTranslated else { return }
        cancelPendingHistory()
        // Старый перевод не показываем, пока грузится новый.
        if currentResult?.source != text { phase = .loading }
        translateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            await self?.run(text)
        }
    }

    func translateNow() {
        translateTask?.cancel()
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lastTranslated = ""
        translateTask = Task { [weak self] in await self?.run(text) }
    }

    /// Пока Gemini думает (1–3 с), показываем быстрый перевод Google, затем заменяем полным ответом.
    private func run(_ text: String) async {
        lastTranslated = text
        let direction = Direction.detect(text)
        if let cached = store?.cached(text, direction: direction) {
            show(cached, final: true)
            return
        }
        if currentResult?.source != text { phase = .loading }
        refiningText = text
        defer { if refiningText == text { refiningText = nil } }

        let preview = Task { [weak self] in
            guard let quick = try? await GoogleFallback().translate(text, direction: direction) else { return }
            guard let self, !Task.isCancelled, self.refiningText == text, self.isCurrent(text) else { return }
            self.show(quick, final: false)
        }
        defer { preview.cancel() }

        do {
            let result = try await translator.translate(text)
            guard !Task.isCancelled, isCurrent(text) else { return }
            refiningText = nil
            show(result, final: true)
            if pendingSave {
                pendingSave = false
                if !isSaved { toggleSave() }
            }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, isCurrent(text) else { return }
            phase = .error(error.localizedDescription)
        }
    }

    private func show(_ result: TranslationResult, final: Bool) {
        let sameWord = chatWordKey == key(result)
        phase = .result(result)
        isSaved = store?.isSaved(result) ?? false
        if !sameWord {
            stopChat()
            chat = final ? (store?.chat(for: result) ?? []) : []
            chatWordKey = final ? key(result) : nil
            chatError = nil
            contentTab = .examples
        }
        if final { scheduleHistory(result) }
    }

    // MARK: - История: слово попадает туда, если на нём задержались, а не при каждой букве

    private func scheduleHistory(_ result: TranslationResult) {
        historyTask?.cancel()
        pendingHistory = result
        historyTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            self?.commitHistoryNow()
        }
    }

    private func commitHistoryNow() {
        historyTask?.cancel()
        guard let result = pendingHistory else { return }
        pendingHistory = nil
        store?.recordHistory(result)
    }

    private func cancelPendingHistory() {
        historyTask?.cancel()
        pendingHistory = nil
    }

    // MARK: - Действия

    func toggleSave() {
        guard let result = currentResult, let store else { return }
        if isRefining && !isSaved {
            pendingSave = true
            flash("Сохраню, когда загрузятся примеры")
            return
        }
        commitHistoryNow()
        if let id = store.savedID(for: result) {
            try? store.delete(id: id)
            isSaved = false
            flash("Удалено из сохранённых")
        } else {
            do {
                try store.save(result)
                isSaved = true
                flash("Сохранено ★")
            } catch {
                flash("Не сохранилось: \(error.localizedDescription)")
            }
        }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        lastPasteboardChange = NSPasteboard.general.changeCount
        flash("Скопировано: \(text)")
    }

    func copyTranslationAndHide() {
        guard let result = currentResult else { return }
        copy(result.translation)
        hide()
    }

    func flash(_ message: String) {
        toast = message
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if self?.toast == message { self?.toast = nil }
        }
    }

    func escape() {
        if screen != .translate {
            screen = .translate
            focusToken += 1
        } else {
            hide()
        }
    }

    // MARK: - Диалог

    func sendChat() {
        let question = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isStreaming, let word = currentResult else { return }
        guard let apiKey else {
            chatError = "Нужен ключ Gemini (⌘/)"
            return
        }
        chatInput = ""
        commitHistoryNow()
        chatWordKey = key(word)
        contentTab = .chat
        chatError = nil
        chat.append(ChatMessage(role: .user, text: question))
        let history = chat
        let answerID = UUID()
        chat.append(ChatMessage(role: .model, text: "", id: answerID))
        isStreaming = true

        chatTask = Task { [weak self] in
            do {
                for try await chunk in ChatClient(apiKey: apiKey).stream(history, about: word) {
                    guard let self, !Task.isCancelled else { return }
                    if let index = self.chat.firstIndex(where: { $0.id == answerID }) {
                        self.chat[index].text += chunk
                    }
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.chatError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            guard let self, !Task.isCancelled else { return }
            self.isStreaming = false
            self.chat.removeAll { $0.id == answerID && $0.text.isEmpty }
            self.store?.saveChat(self.chat, for: word)
        }
    }

    func clearChat() {
        guard let word = currentResult else { return }
        stopChat()
        chat = []
        chatError = nil
        store?.saveChat([], for: word)
        contentTab = .examples
    }

    private func stopChat() {
        chatTask?.cancel()
        chatTask = nil
        isStreaming = false
    }

    // MARK: - Озвучка: везде один выбранный голос Gemini, аудио кэшируется на диске

    func speak(_ text: String) {
        if speechPlaying == text || speechLoading == text {
            stopSpeech()
            return
        }
        stopSpeech()
        guard let apiKey else {
            flash("озвучке нужен ключ gemini (⌘/)")
            return
        }
        speechLoading = text
        let voice = self.voice
        Task { [weak self] in
            var data: Data?
            for attempt in 0..<3 where data == nil {
                if attempt > 0 { try? await Task.sleep(nanoseconds: 800_000_000) }
                data = try? await SpeechClient(apiKey: apiKey, voice: voice).audio(for: text)
            }
            guard let self, self.speechLoading == text else { return }
            // Другим голосом не подменяем: лучше тишина и сообщение.
            guard let data, let player = try? AVAudioPlayer(data: data) else {
                self.speechLoading = nil
                self.flash("озвучка не ответила, попробуй ещё раз")
                return
            }
            self.player = player
            player.play()
            self.markPlaying(text, duration: player.duration)
        }
    }

    private func markPlaying(_ text: String, duration: TimeInterval) {
        speechLoading = nil
        speechPlaying = text
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            if self?.speechPlaying == text { self?.speechPlaying = nil }
        }
    }

    private func stopSpeech() {
        player?.stop()
        speechLoading = nil
        speechPlaying = nil
    }

    // MARK: - Библиотека

    func showLibrary(_ tab: LibraryTab? = nil) {
        commitHistoryNow()
        if let tab { libraryTab = tab }
        revealed = []
        reloadLibrary()
        screen = .library
    }

    func toggleLibrary() {
        if screen == .library {
            screen = .translate
            focusToken += 1
        } else {
            showLibrary()
        }
    }

    func switchLibraryTab() {
        selectLibraryTab(libraryTab == .recent ? .saved : .recent)
    }

    func selectLibraryTab(_ tab: LibraryTab) {
        libraryTab = tab
        revealed = []
        reloadLibrary()
    }

    func reloadLibrary() {
        switch libraryTab {
        case .recent: libraryItems = (try? store?.history(search: librarySearch)) ?? []
        case .saved: libraryItems = (try? store?.all(search: librarySearch)) ?? []
        }
    }

    func delete(_ item: SavedWord) {
        switch libraryTab {
        case .recent: try? store?.deleteHistory(id: item.id)
        case .saved: try? store?.delete(id: item.id)
        }
        reloadLibrary()
        if let current = currentResult, key(current) == key(item.result) {
            isSaved = store?.isSaved(current) ?? false
        }
    }

    func toggleSaved(_ item: SavedWord) {
        guard let store else { return }
        if let id = store.savedID(for: item.result) {
            try? store.delete(id: id)
        } else {
            try? store.save(item.result)
        }
        reloadLibrary()
    }

    func open(_ item: SavedWord) {
        translateTask?.cancel()
        refiningText = nil
        input = item.result.source
        lastTranslated = item.result.source
        chatWordKey = nil
        show(item.result, final: true)
        if !chat.isEmpty { contentTab = .chat }
        screen = .translate
        focusToken += 1
    }

    // MARK: - Настройки

    func openSettings() {
        apiKeyDraft = ""
        apiKey = APIKeyStore.load()
        hasApiKey = apiKey != nil
        launchAtLogin = SMAppService.mainApp.status == .enabled
        hotkeyTrusted = ModifierTap.isTrusted
        screen = .settings
    }

    func saveApiKey() {
        if APIKeyStore.save(apiKeyDraft) {
            apiKeyDraft = ""
            apiKey = APIKeyStore.load()
            hasApiKey = true
            flash("Ключ сохранён в Keychain")
        } else {
            flash("Не удалось сохранить ключ")
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            flash("Автозапуск: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}
