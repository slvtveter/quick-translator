import AppKit
import Carbon
import ServiceManagement
import SwiftUI
import TranslatorCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel()
    private var panel: FloatingPanel!
    private var hotKey: HotKey?
    private var modifierTap: ModifierTap?
    private var trustTimer: Timer?
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--selection-check"), index + 1 < args.count {
            let path = args[index + 1]
            Task { @MainActor in
                let before = NSPasteboard.general.string(forType: .string) ?? "-"
                let app = NSWorkspace.shared.frontmostApplication
                let ax = app.flatMap { SelectionReader.viaAccessibility(pid: $0.processIdentifier) }
                let full = await SelectionReader.read()
                let after = NSPasteboard.general.string(forType: .string) ?? "-"
                let report = "frontmost: \(app?.localizedName ?? "-")\nax: \(ax ?? "nil")\nread: \(full ?? "nil")\nclipboard before: \(before)\nclipboard after: \(after)\n"
                try? report.write(toFile: path, atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
            return
        }
        if let index = args.firstIndex(of: "--trust-check"), index + 1 < args.count {
            try? "accessibility trusted: \(ModifierTap.isTrusted)\n".write(toFile: args[index + 1], atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
            return
        }
        if let index = args.firstIndex(of: "--render-icon"), index + 1 < args.count {
            renderIconSet(to: URL(fileURLWithPath: args[index + 1]))
            NSApp.terminate(nil)
            return
        }

        NSApp.mainMenu = makeMainMenu()
        setUpPanel()
        enableLaunchAtLoginOnce()

        hotKey = HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)) { [weak self] in
            Task { @MainActor in self?.toggle() }
        }
        if hotKey?.isRegistered != true {
            NSLog("QuickTranslate: ⌥Space занят другим приложением")
        }
        setUpModifierTap()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKey(event) == true ? nil : event
        }

        // Прогреваем соединения, чтобы первый перевод не ждал TLS.
        // После сна Mac старые соединения мертвы (часто и Wi-Fi уже другой), поэтому греем и после пробуждения.
        Task.detached { await Translator.warmUp() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            Task.detached {
                // Даём Wi-Fi пару секунд переподключиться.
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await Translator.warmUp()
            }
        }

        if let index = args.firstIndex(of: "--snapshot"), index + 1 < args.count {
            GlassBackground.plainForSnapshots = true
            panel.appearance = NSAppearance(named: .darkAqua)
            runSnapshot(to: URL(fileURLWithPath: args[index + 1]))
            return
        }

        if args.contains("--show") || !model.hasApiKey {
            if !model.hasApiKey { model.openSettings() }
            show()
        }
    }

    private func setUpPanel() {
        panel = FloatingPanel()
        let hosting = NSHostingController(rootView: RootView(model: model))
        hosting.sizingOptions = [.preferredContentSize]
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = .clear
        panel.contentViewController = hosting
        panel.onResignKey = { [weak self] in
            Task { @MainActor in self?.hide() }
        }
        model.hide = { [weak self] in self?.hide() }
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: panel, queue: .main) { [weak panel] _ in
            panel?.invalidateShadow()
        }
    }

    /// ⌘⌥ работает только с «Универсальным доступом». Пока его нет — раз в 2 с проверяем,
    /// не выдали ли (после выдачи мониторы надо пересоздать), и перестаём проверять.
    private func setUpModifierTap() {
        let install = { [weak self] in
            self?.modifierTap = ModifierTap { Task { @MainActor in self?.toggle() } }
        }
        install()
        model.hotkeyTrusted = ModifierTap.isTrusted
        guard !ModifierTap.isTrusted else { return }
        if !UserDefaults.standard.bool(forKey: "accessibilityRequested") {
            UserDefaults.standard.set(true, forKey: "accessibilityRequested")
            ModifierTap.requestAccess()
        }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard ModifierTap.isTrusted else { return }
            timer.invalidate()
            Task { @MainActor in
                install()
                self?.model.hotkeyTrusted = true
            }
        }
    }

    /// Автозапуск при входе включаем один раз по умолчанию; если потом выключить в настройках — не трогаем.
    private func enableLaunchAtLoginOnce() {
        let key = "launchAtLoginConfigured"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        do {
            try SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: key)
        } catch {
            NSLog("QuickTranslate: автозапуск не включился: \(error.localizedDescription)")
        }
        model.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Повторный запуск (двойной клик по приложению) — просто показать окно.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return false
    }

    /// Без меню «Правка» в приложении-агенте не работают ⌘C / ⌘V / ⌘A в полях ввода.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    // MARK: - Показ и скрытие

    func toggle() {
        panel.isVisible ? hide() : showWithSelection()
    }

    func show() {
        model.willShow()
        if !panel.isVisible { panel.positionOnActiveScreen() }
        present()
    }

    /// По горячей клавише: сначала забираем выделение из активного приложения, пока оно ещё активно.
    private var showingTask: Task<Void, Never>?

    func showWithSelection() {
        guard showingTask == nil else { return }
        showingTask = Task { @MainActor in
            let selection = await SelectionReader.read()
            model.willShow(selection: selection)
            if !panel.isVisible { panel.positionOnActiveScreen() }
            present()
            showingTask = nil
        }
    }

    private func showLibrary(_ tab: AppModel.LibraryTab) {
        model.showLibrary(tab)
        if !panel.isVisible { panel.positionOnActiveScreen() }
        present()
    }

    private func present() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        model.didHide()
        // Возвращаем фокус приложению, из которого вызвали переводчик.
        NSApp.hide(nil)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard panel.isKeyWindow else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if event.keyCode == UInt16(kVK_Escape) {
            model.escape()
            return true
        }
        if event.keyCode == UInt16(kVK_Tab), model.screen == .library, !flags.contains(.command) {
            model.switchLibraryTab()
            return true
        }
        // По keyCode, чтобы работало в любой раскладке: ⌘< (Б) — слова, ⌘> (Ю) — сохранить.
        let bare = flags.subtracting([.numericPad, .function])
        guard bare == .command else { return false }
        switch (key, event.keyCode) {
        case (_, UInt16(kVK_ANSI_Period)), (_, UInt16(kVK_RightArrow)), ("s", _), (_, UInt16(kVK_ANSI_S)):
            model.toggleSave()
        case (_, UInt16(kVK_ANSI_Comma)), (_, UInt16(kVK_LeftArrow)), ("l", _), (_, UInt16(kVK_ANSI_L)):
            model.toggleLibrary()
        case ("1", _):
            model.showLibrary(.recent)
        case ("2", _):
            model.showLibrary(.saved)
        case (_, UInt16(kVK_ANSI_Slash)):
            model.screen == .settings ? model.escape() : model.openSettings()
        case (_, UInt16(kVK_Return)):
            model.copyTranslationAndHide()
        case ("w", _), (_, UInt16(kVK_ANSI_W)):
            hide()
        default:
            return false
        }
        return true
    }

    // MARK: - Иконка приложения для сборки

    private func renderIconSet(to directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let pixels = base * scale
                let image = AppIcon.image(size: CGFloat(pixels))
                let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
                writePNG(image, pixels: pixels, to: directory.appendingPathComponent(name))
            }
        }
    }

    private func writePNG(_ image: NSImage, pixels: Int, to url: URL) {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    // MARK: - Самопроверка: прогон сценария и снимки окна в PNG

    private func runSnapshot(to directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var log = "hotkey ⌥Space registered: \(hotKey?.isRegistered == true)\n"
        Task { @MainActor in
            show()
            try? await Task.sleep(nanoseconds: 400_000_000)
            snap("00-empty", to: directory)

            for (name, word) in [("01-en", "bother"), ("03-ru", "собеседование"), ("04-typo", "recieve")] {
                model.input = word
                model.inputChanged()
                try? await Task.sleep(nanoseconds: 150_000_000)
                // Сразу после ввода нового слова старый перевод показываться не должен.
                log += "\(word): сразу после ввода phase=\(phaseName) shownSource=\(model.currentResult?.source ?? "-")\n"
                if name == "03-ru" { snap("02-loading", to: directory) }
                let started = Date()
                var firstShown: TimeInterval?
                for _ in 0..<300 where model.currentResult?.source != word || model.isRefining {
                    if case .error = model.phase { break }
                    if firstShown == nil, model.currentResult?.source == word {
                        firstShown = Date().timeIntervalSince(started)
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                let full = Date().timeIntervalSince(started)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                log += "  first=\(firstShown.map { String(format: "%.2fs", $0) } ?? "-") full=\(String(format: "%.2fs", full)) provider=\(model.currentResult?.provider ?? "-") corrected=\(model.currentResult?.corrected ?? "-") examples=\(model.currentResult?.examples.count ?? 0)\n"
                snap(name, to: directory)
                if word == "bother" { model.toggleSave() }
            }

            // Озвучка
            if let word = model.currentResult?.englishWord {
                let started = Date()
                model.speak(word)
                for _ in 0..<200 where model.speechPlaying == nil {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                log += "speech \(word): playing=\(model.speechPlaying != nil) voice=\(model.voice) after=\(String(format: "%.2fs", Date().timeIntervalSince(started)))\n"
            }

            // Диалог о слове
            model.input = "give up"
            model.translateNow()
            for _ in 0..<300 where model.currentResult?.source != "give up" || model.isRefining {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            for question in ["я не понял, как это использовать, объясни проще", "а чем отличается от quit?"] {
                model.chatInput = question
                let started = Date()
                model.sendChat()
                snap("05-chat-typing", to: directory)
                for _ in 0..<600 where model.isStreaming {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                log += "chat «\(question)»: \(String(format: "%.2fs", Date().timeIntervalSince(started))) error=\(model.chatError ?? "-") answer=\(model.chat.last?.text.prefix(80) ?? "")…\n"
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
            snap("06-chat", to: directory)
            model.contentTab = .examples
            try? await Task.sleep(nanoseconds: 300_000_000)
            snap("07-chat-examples-tab", to: directory)

            // Библиотека
            model.input = "погода"
            model.inputChanged()
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            hide()
            try? await Task.sleep(nanoseconds: 300_000_000)
            showLibrary(.recent)
            try? await Task.sleep(nanoseconds: 500_000_000)
            log += "recent: \(model.libraryItems.map { "\($0.result.source)\($0.isSaved ? "★" : "")\($0.hasChat ? "💬" : "")" })\n"
            model.hoveredWord = model.libraryItems.first?.id
            try? await Task.sleep(nanoseconds: 300_000_000)
            snap("08-recent", to: directory)
            model.hoveredWord = nil
            model.switchLibraryTab()
            try? await Task.sleep(nanoseconds: 400_000_000)
            log += "saved: \(model.libraryItems.map(\.result.source))\n"
            snap("09-saved", to: directory)

            // Открыть слово с диалогом из истории — должен открыться диалог
            model.selectLibraryTab(.recent)
            if let withChat = model.libraryItems.first(where: { $0.hasChat }) {
                model.open(withChat)
                try? await Task.sleep(nanoseconds: 500_000_000)
                log += "open \(withChat.result.source): tab=\(model.contentTab == .chat ? "chat" : "examples") messages=\(model.chat.count)\n"
                snap("10-reopened-chat", to: directory)
            }

            // ⌘⌥: какие последовательности модификаторов открывают окно
            var fired = 0
            let tap = ModifierTap { fired += 1 }
            let cases: [(String, [NSEvent.ModifierFlags?], Int)] = [
                ("⌘ → ⌘⌥ → ⌥ → пусто", [[.command], [.command, .option], [.option], []], 1),
                ("⌥ → ⌘⌥ → ⌘ → пусто", [[.option], [.command, .option], [.command], []], 1),
                ("⌘⌥ + клавиша (⌘⌥Esc)", [[.command, .option], nil, []], 0),
                ("⌘⌥⇧", [[.command, .option], [.command, .option, .shift], [.command, .option], []], 0),
                ("только ⌘", [[.command], []], 0),
                ("печать букв, потом ⌘⌥", [nil, nil, [.command], [.command, .option], []], 1),
                ("⌘C, потом ⌘⌥", [[.command], nil, [], [.option], [.command, .option], []], 1),
            ]
            for (name, steps, expected) in cases {
                fired = 0
                for step in steps {
                    if let step { tap.handle(flags: step) } else { tap.interrupt() }
                }
                log += "tap \(name): fired=\(fired) expected=\(expected) \(fired == expected ? "OK" : "FAIL")\n"
            }
            fired = 0
            tap.handle(flags: [.command, .option])
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            tap.handle(flags: [])
            log += "tap долгое удержание 1с: fired=\(fired) expected=0 \(fired == 0 ? "OK" : "FAIL")\n"
            log += "accessibility trusted: \(ModifierTap.isTrusted)\n"

            model.openSettings()
            try? await Task.sleep(nanoseconds: 500_000_000)
            snap("11-settings", to: directory)
            log += "panel frame: \(panel.frame)\n"
            try? log.write(to: directory.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }

    private var phaseName: String {
        switch model.phase {
        case .idle: return "idle"
        case .loading: return "loading"
        case .result: return "result"
        case .error: return "error"
        }
    }

    private func snap(_ name: String, to directory: URL) {
        guard let view = panel.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("\(name).png"))
    }
}
