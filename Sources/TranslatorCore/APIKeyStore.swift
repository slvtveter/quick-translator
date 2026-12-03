import Foundation

/// Ключ Gemini хранится в macOS Keychain. Работаем через /usr/bin/security:
/// у ad-hoc подписанного приложения подпись меняется при каждой сборке,
/// и прямой доступ через SecItem каждый раз спрашивал бы разрешение.
public enum APIKeyStore {
    public static let service = "quicktranslate:gemini-api-key"

    public static func load() -> String? {
        if let env = ProcessInfo.processInfo.environment["GEMINI_API_KEY"], !env.isEmpty {
            return env
        }
        let output = run(["find-generic-password", "-s", service, "-w"], stdin: nil)
        guard output.status == 0 else { return nil }
        let key = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// Ключ передаётся через stdin интерактивного режима `security -i`, а не аргументом.
    @discardableResult
    public static func save(_ key: String) -> Bool {
        let cleaned = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !cleaned.contains("\""), !cleaned.contains("\n") else { return false }
        let command = "add-generic-password -U -a \"\(NSUserName())\" -s \"\(service)\" -w \"\(cleaned)\"\n"
        return run(["-i"], stdin: command).status == 0 && load() == cleaned
    }

    private static func run(_ arguments: [String], stdin: String?) -> (status: Int32, stdout: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        let input = Pipe()
        process.standardInput = input
        do {
            try process.run()
        } catch {
            return (-1, "")
        }
        if let stdin {
            input.fileHandleForWriting.write(Data(stdin.utf8))
        }
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
