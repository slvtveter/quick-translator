import SwiftUI
import TranslatorCore

// Стиль: минимализм как в терминале — моноширинный шрифт, оттенки серого, почти без иконок,
// никаких постоянных анимаций (окно в фоне не должно ничего потреблять).
// Без полного Xcode в SDK нет плагина макросов SwiftUI, поэтому @State не используем:
// всё состояние живёт в AppModel.

func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
    .system(size: size, weight: weight, design: .monospaced)
}

struct RootView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            switch model.screen {
            case .translate: TranslateView(model: model)
            case .library: LibraryView(model: model)
            case .settings: SettingsView(model: model)
            }
            Footer(model: model)
        }
        .frame(width: 580)
        .modifier(GlassBackground())
    }
}

/// Liquid Glass (NSGlassEffectView) на macOS 26+, на старых системах — обычная размытая подложка.
struct GlassBackground: ViewModifier {
    /// Для самопроверки: снимок окна (cacheDisplay) не умеет рисовать стекло, подкладываем сплошной фон.
    nonisolated(unsafe) static var plainForSnapshots = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        content
            .background {
                if Self.plainForSnapshots {
                    Color(white: 0.14)
                } else if #available(macOS 26.0, *) {
                    GlassView()
                } else {
                    VisualEffect()
                }
            }
            .clipShape(shape)
    }
}

@available(macOS 26.0, *)
struct GlassView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSGlassEffectView {
        let view = NSGlassEffectView()
        view.cornerRadius = 16
        return view
    }

    func updateNSView(_ nsView: NSGlassEffectView, context: Context) {}
}

// MARK: - Перевод

struct TranslateView: View {
    @ObservedObject var model: AppModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("›")
                    .font(mono(20, .medium))
                    .foregroundStyle(.tertiary)
                TextField("слово или фраза", text: $model.input)
                    .textFieldStyle(.plain)
                    .font(mono(19))
                    .focused($focused)
                    .onSubmit { model.translateNow() }
                    .onChange(of: model.input) { model.inputChanged() }
                if !model.input.isEmpty {
                    Text(Direction.detect(model.input) == .enToRu ? "en→ru" : "ru→en")
                        .font(mono(11))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 56)

            switch model.phase {
            case .result(let result):
                Divider().opacity(0.3)
                ResultView(model: model, result: result)
            case .loading:
                Divider().opacity(0.3)
                Text("…")
                    .font(mono(15))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .error(let message):
                Divider().opacity(0.3)
                ErrorView(message: message, hasKey: model.hasApiKey)
            case .idle:
                EmptyView()
            }
        }
        .onAppear { focusInput() }
        .onChange(of: model.focusToken) { focusInput() }
    }

    private func focusInput() {
        focused = true
        DispatchQueue.main.async {
            NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
        }
    }
}

struct ResultView: View {
    @ObservedObject var model: AppModel
    let result: TranslationResult

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Text(result.translation)
                    .font(mono(21, .semibold))
                    .textSelection(.enabled)
                    .onTapGesture { model.copy(result.translation) }
                    .help("Нажми, чтобы скопировать")
                SpeakButton(model: model, text: result.englishWord, size: 14)
                Spacer(minLength: 8)
                Button(action: model.toggleSave) {
                    Image(systemName: model.isSaved ? "star.fill" : "star")
                        .font(.system(size: 14))
                        .foregroundStyle(model.isSaved ? .primary : .tertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.isSaved ? "Убрать из сохранённых (⌘>)" : "Сохранить (⌘>)")
            }

            meta

            if !result.alternatives.isEmpty {
                FlowLayout(spacing: 0) {
                    ForEach(Array(result.alternatives.enumerated()), id: \.offset) { index, alt in
                        HStack(spacing: 0) {
                            if index > 0 { Text("  ·  ").foregroundStyle(.quaternary) }
                            Text(alt)
                                .onTapGesture { model.copy(alt) }
                                .help("Скопировать")
                        }
                    }
                }
                .font(mono(12.5))
                .foregroundStyle(.secondary)
            }

            if !model.chat.isEmpty {
                ContentTabs(model: model)
                    .padding(.top, 4)
            }

            if model.contentTab == .chat && !model.chat.isEmpty {
                ChatListView(model: model)
            } else if !result.examples.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(result.examples, id: \.self) { example in
                        ExampleRow(model: model, example: example, word: result.englishWord)
                    }
                }
                .padding(.top, 4)
            }

            if let error = model.chatError {
                Text("! \(error)")
                    .font(mono(11.5))
                    .foregroundStyle(.secondary)
            }

            if result.provider != "gemini" {
                Text(model.isRefining ? "… примеры загружаются" : "google · без примеров: \(result.fallbackReason ?? "gemini не ответил")")
                    .font(mono(11))
                    .foregroundStyle(.tertiary)
            } else {
                ChatBar(model: model, word: result)
                    .padding(.top, 4)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var meta: some View {
        let parts = [result.corrected.map { "исправлено: \($0)" }, result.transcription, result.partOfSpeech].compactMap { $0 }
        return Text(parts.joined(separator: "  ·  "))
            .font(mono(12))
            .foregroundStyle(.tertiary)
            .padding(.top, -4)
    }
}

struct ExampleRow: View {
    @ObservedObject var model: AppModel
    let example: Example
    let word: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                highlighted(example.en, word: word)
                    .font(mono(13))
                Text(example.ru)
                    .font(mono(12))
                    .foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
            Spacer(minLength: 8)
            SpeakButton(model: model, text: example.en, size: 11)
        }
    }

    /// Жирным — слова примера, похожие на изучаемое (bother → bothered).
    private func highlighted(_ sentence: String, word: String) -> Text {
        let stems = word.lowercased().split(separator: " ")
            .filter { $0.count > 2 }
            .map { String($0.prefix(max(3, min($0.count - 1, 5)))) }
        var text = Text("")
        for (index, token) in sentence.split(separator: " ", omittingEmptySubsequences: false).enumerated() {
            let piece = (index == 0 ? "" : " ") + token
            let lower = token.lowercased()
            text = text + (stems.contains(where: { lower.contains($0) }) ? Text(piece).bold() : Text(piece))
        }
        return text
    }
}

struct ContentTabs: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            tab("примеры", selected: model.contentTab == .examples) { model.contentTab = .examples }
            tab("диалог(\(model.chat.filter { $0.role == .user }.count))", selected: model.contentTab == .chat) {
                model.contentTab = .chat
            }
            Spacer()
            if model.contentTab == .chat {
                Text("очистить")
                    .foregroundStyle(.tertiary)
                    .onTapGesture(perform: model.clearChat)
                    .help("Удалить диалог об этом слове")
            }
        }
        .font(mono(11.5))
    }

    private func tab(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Text(title)
            .foregroundStyle(selected ? .primary : .tertiary)
            .underline(selected)
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
    }
}

// MARK: - Диалог

struct ChatListView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if estimatedHeight > 300 {
            ScrollViewReader { proxy in
                ScrollView {
                    messages.padding(.trailing, 8)
                    Color.clear.frame(height: 1).id("bottom")
                }
                .scrollIndicators(.never)
                .frame(height: 300)
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: model.chat.last?.text) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        } else {
            messages
        }
    }

    private var messages: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(model.chat) { message in
                MessageView(message: message)
            }
        }
    }

    /// Высоту текста не измерить без @State, поэтому прикидываем по длине.
    private var estimatedHeight: CGFloat {
        model.chat.reduce(0) { sum, message in
            let lines = message.text.split(separator: "\n", omittingEmptySubsequences: false)
                .reduce(0) { $0 + max(1, $1.count / 60 + 1) }
            return sum + CGFloat(lines) * 18 + 10
        }
    }
}

struct MessageView: View {
    let message: ChatMessage

    var body: some View {
        switch message.role {
        case .user:
            Text("› " + message.text)
                .font(mono(12.5))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        case .model:
            Text(message.text.isEmpty ? AttributedString("…") : markdown(message.text))
                .font(mono(12.5))
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 14)
        }
    }

    private func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

struct ChatBar: View {
    @ObservedObject var model: AppModel
    let word: TranslationResult
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text("?")
                .font(mono(13, .medium))
                .foregroundStyle(focused ? .secondary : .tertiary)
            TextField("спросить про «\(word.corrected ?? word.source)»", text: $model.chatInput)
                .textFieldStyle(.plain)
                .font(mono(12.5))
                .focused($focused)
                .onSubmit { model.sendChat() }
            if model.isStreaming {
                Text("…").font(mono(12.5)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(Color.primary.opacity(focused ? 0.07 : 0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - Кнопки

struct SpeakButton: View {
    @ObservedObject var model: AppModel
    let text: String
    var size: CGFloat = 14

    var body: some View {
        let active = model.speechPlaying == text || model.speechLoading == text
        Button { model.speak(text) } label: {
            Image(systemName: "speaker.wave.2")
                .font(.system(size: size))
                .foregroundStyle(active ? .primary : .tertiary)
                .opacity(model.speechLoading == text ? 0.5 : 1)
                .frame(width: size + 10, height: size + 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Произношение")
    }
}

struct ErrorView: View {
    let message: String
    let hasKey: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("! \(message)")
            if !hasKey {
                Text("добавь ключ gemini: ⌘/").foregroundStyle(.secondary)
            }
        }
        .font(mono(12.5))
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Библиотека: недавние и сохранённые

struct LibraryView: View {
    @ObservedObject var model: AppModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("/")
                    .font(mono(18, .medium))
                    .foregroundStyle(.tertiary)
                TextField("поиск", text: $model.librarySearch)
                    .textFieldStyle(.plain)
                    .font(mono(16))
                    .focused($focused)
                HStack(spacing: 12) {
                    ForEach(AppModel.LibraryTab.allCases, id: \.self) { tab in
                        Text(tab == .recent ? "недавние" : "сохранённые")
                            .foregroundStyle(model.libraryTab == tab ? .primary : .tertiary)
                            .underline(model.libraryTab == tab)
                            .contentShape(Rectangle())
                            .onTapGesture { model.selectLibraryTab(tab) }
                    }
                    Text(model.hideTranslations ? "показать" : "скрыть")
                        .foregroundStyle(model.hideTranslations ? .primary : .tertiary)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            model.hideTranslations.toggle()
                            model.revealed = []
                        }
                        .help("Режим повторения: скрыть переводы, показывать по клику")
                }
                .font(mono(11.5))
            }
            .padding(.horizontal, 18)
            .frame(height: 52)
            Divider().opacity(0.3)

            if model.libraryItems.isEmpty {
                Text(emptyText)
                    .font(mono(12.5))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.libraryItems) { item in
                            LibraryRow(model: model, item: item)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .scrollIndicators(.never)
                .frame(height: min(CGFloat(model.libraryItems.count) * 34 + 8, 420))
            }
        }
        .onAppear { focused = true }
    }

    private var emptyText: String {
        if !model.librarySearch.isEmpty { return "ничего не найдено" }
        switch model.libraryTab {
        case .recent: return "пусто — здесь появятся слова, которые ты переводишь"
        case .saved: return "пусто — сохраняй слова через ⌘>"
        }
    }
}

struct LibraryRow: View {
    @ObservedObject var model: AppModel
    let item: SavedWord

    var body: some View {
        let hidden = model.hideTranslations && !model.revealed.contains(item.id)
        let hovered = model.hoveredWord == item.id
        HStack(spacing: 10) {
            Text(item.result.corrected ?? item.result.source)
                .font(mono(13.5, .semibold))
                .lineLimit(1)
                .frame(width: 190, alignment: .leading)
            Text(hidden ? "···" : item.result.translation)
                .font(mono(13))
                .foregroundStyle(hidden ? .tertiary : .secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if hovered {
                HStack(spacing: 12) {
                    if model.libraryTab == .recent {
                        Text(item.isSaved ? "★" : "☆")
                            .onTapGesture { model.toggleSaved(item) }
                            .help(item.isSaved ? "Убрать из сохранённых" : "Сохранить")
                    }
                    Text("удалить")
                        .onTapGesture { model.delete(item) }
                }
                .font(mono(11.5))
                .foregroundStyle(.secondary)
            } else {
                Text(marks(item) + shortDate(item.createdAt))
                    .font(mono(11))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 34)
        .background(hovered ? Color.primary.opacity(0.05) : .clear)
        .contentShape(Rectangle())
        .onHover { model.hoveredWord = $0 ? item.id : (model.hoveredWord == item.id ? nil : model.hoveredWord) }
        .onTapGesture {
            if hidden {
                model.revealed.insert(item.id)
            } else {
                model.open(item)
            }
        }
    }

    /// «★» — сохранено, «¶» — есть диалог.
    private func marks(_ item: SavedWord) -> String {
        var marks = ""
        if model.libraryTab == .recent && item.isSaved { marks += "★ " }
        if item.hasChat { marks += "¶ " }
        return marks
    }

    private func shortDate(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        switch seconds {
        case ..<60: return "сейчас"
        case ..<3600: return "\(Int(seconds / 60)) мин"
        case ..<86400: return "\(Int(seconds / 3600)) ч"
        case ..<(86400 * 7): return "\(Int(seconds / 86400)) д"
        default: return date.formatted(.dateTime.day().month(.twoDigits).locale(Locale(identifier: "ru_RU")))
        }
    }
}

// MARK: - Настройки

struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("настройки").font(mono(15, .semibold))

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("ключ gemini")
                    Spacer()
                    Text(model.hasApiKey ? "в keychain ✓" : "не задан")
                        .foregroundStyle(model.hasApiKey ? .secondary : .primary)
                }
                HStack {
                    SecureField(model.hasApiKey ? "вставь новый ключ, чтобы заменить" : "вставь ключ", text: $model.apiKeyDraft)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        .onSubmit(model.saveApiKey)
                    Button("сохранить", action: model.saveApiKey)
                        .buttonStyle(.plain)
                        .foregroundStyle(model.apiKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty ? .tertiary : .primary)
                        .disabled(model.apiKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Link("получить ключ → aistudio.google.com/apikey", destination: URL(string: "https://aistudio.google.com/apikey")!)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("голос")
                    SpeakButton(model: model, text: "Hello! Nice to meet you.", size: 12)
                    Spacer()
                }
                HStack(spacing: 14) {
                    ForEach(SpeechClient.voices, id: \.self) { voice in
                        Text(voice.lowercased())
                            .foregroundStyle(model.voice == voice ? .primary : .tertiary)
                            .underline(model.voice == voice)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                model.voice = voice
                                model.speak("Hello! Nice to meet you.")
                            }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("⌘⌥ — открыть окно")
                    Spacer()
                    if model.hotkeyTrusted {
                        Text("работает ✓").foregroundStyle(.secondary)
                    } else {
                        Text("дать доступ →")
                            .contentShape(Rectangle())
                            .onTapGesture { ModifierTap.requestAccess(); ModifierTap.openAccessibilitySettings() }
                    }
                }
                if !model.hotkeyTrusted {
                    Text("нужен «Универсальный доступ» для QuickTranslate. пока его нет — ⌥space")
                        .foregroundStyle(.tertiary)
                }
            }

            HStack {
                Text("запускать при входе в систему")
                Spacer()
                Text(model.launchAtLogin ? "[x]" : "[ ]")
                    .contentShape(Rectangle())
                    .onTapGesture { model.setLaunchAtLogin(!model.launchAtLogin) }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("⌘⌥ или ⌥space — открыть  ·  перевод: \(GeminiClient.defaultModel)")
                Text("база: " + WordStore.defaultURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(.tertiary)

            HStack {
                Text("показать базу в finder")
                    .onTapGesture { NSWorkspace.shared.activateFileViewerSelecting([WordStore.defaultURL]) }
                Spacer()
                Text("выйти")
                    .onTapGesture { NSApp.terminate(nil) }
            }
            .foregroundStyle(.secondary)
        }
        .font(mono(12.5))
        .padding(18)
    }
}

// MARK: - Общие элементы

struct Footer: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack {
            Text(model.toast ?? hints)
                .foregroundStyle(model.toast == nil ? .tertiary : .secondary)
            Spacer()
        }
        .font(mono(10.5))
        .padding(.horizontal, 18)
        .frame(height: 26)
        .background(Color.primary.opacity(0.03))
    }

    private var hints: String {
        switch model.screen {
        case .translate:
            if model.currentResult != nil {
                return "⌘> сохранить  ⌘< слова  ⌘⏎ копировать  tab спросить  esc"
            }
            return "⏎ перевести  ⌘< слова  ⌘/ настройки  esc"
        case .library: return "tab недавние/сохранённые  клик открыть  ⌘< или esc назад"
        case .settings: return "esc назад"
        }
    }
}

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Переносит варианты перевода на новую строку, когда не помещаются.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
