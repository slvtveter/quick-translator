import AppKit
import ApplicationServices

/// Срабатывает, когда зажали ровно ⌘ и ⌥ и отпустили, не нажав между ними ничего другого.
/// Комбинации вроде ⌘⌥Esc или ⌘⌥+клик не считаются.
/// Глобальные события клавиатуры macOS отдаёт только с разрешением «Универсальный доступ».
final class ModifierTap {
    private let action: () -> Void
    private var monitors: [Any] = []
    private var armedAt: Date?
    private var held: NSEvent.ModifierFlags = []
    private var cancelled = false
    private var maxHold: TimeInterval = 0.8

    init(action: @escaping () -> Void) {
        self.action = action
        let flags: (NSEvent) -> Void = { [weak self] in self?.flagsChanged($0) }
        let interrupt: (NSEvent) -> Void = { [weak self] _ in self?.interrupt() }
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]

        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: interrupt) { monitors.append(m) }
        // Когда окно переводчика активно, события приходят в локальный монитор, а не в глобальный.
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] in self?.flagsChanged($0); return $0 }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] in self?.interrupt(); return $0 }) {
            monitors.append(m)
        }
    }

    deinit { monitors.forEach(NSEvent.removeMonitor) }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Показывает системный запрос на «Универсальный доступ» (один раз, дальше macOS не спрашивает).
    static func requestAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    private func flagsChanged(_ event: NSEvent) {
        handle(flags: event.modifierFlags)
    }

    /// Нажали клавишу или кликнули: если при этом держали модификаторы — это не наше сочетание.
    func interrupt() {
        if !held.isEmpty { cancelled = true }
        armedAt = nil
    }

    func handle(flags raw: NSEvent.ModifierFlags) {
        let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
        let flags = raw.intersection(relevant)
        held = flags
        if flags.isEmpty {
            if let armedAt, !cancelled, Date().timeIntervalSince(armedAt) < maxHold {
                action()
            }
            armedAt = nil
            cancelled = false
        } else if !flags.isSubset(of: [.command, .option]) {
            cancelled = true
            armedAt = nil
        } else if flags == [.command, .option], !cancelled, armedAt == nil {
            armedAt = Date()
        }
    }
}
