import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// SQLite-база: сохранённые слова (`words`) и кэш уже переведённого (`cache`).
public final class WordStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()

    public static var defaultURL: URL {
        if let custom = ProcessInfo.processInfo.environment["QUICKTRANSLATE_DB"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("QuickTranslate/words.sqlite")
    }

    public init(url: URL = WordStore.defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            throw TranslateError.badResponse("не удалось открыть базу \(url.path)")
        }
        try exec("""
        CREATE TABLE IF NOT EXISTS words (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source_key TEXT NOT NULL,
            direction TEXT NOT NULL,
            source TEXT NOT NULL,
            translation TEXT NOT NULL,
            payload TEXT NOT NULL,
            created_at REAL NOT NULL,
            UNIQUE(source_key, direction)
        );
        CREATE TABLE IF NOT EXISTS cache (
            source_key TEXT NOT NULL,
            direction TEXT NOT NULL,
            payload TEXT NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY(source_key, direction)
        );
        CREATE TABLE IF NOT EXISTS history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source_key TEXT NOT NULL,
            direction TEXT NOT NULL,
            translation TEXT NOT NULL,
            payload TEXT NOT NULL,
            used_at REAL NOT NULL,
            UNIQUE(source_key, direction)
        );
        CREATE TABLE IF NOT EXISTS chats (
            source_key TEXT NOT NULL,
            direction TEXT NOT NULL,
            messages TEXT NOT NULL,
            updated_at REAL NOT NULL,
            PRIMARY KEY(source_key, direction)
        );
        """)
    }

    deinit { sqlite3_close(db) }

    // MARK: - Сохранённые слова

    @discardableResult
    public func save(_ result: TranslationResult) throws -> Int64 {
        try withLock {
            let stmt = try prepare("""
            INSERT INTO words (source_key, direction, source, translation, payload, created_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(source_key, direction) DO UPDATE SET
                translation = excluded.translation, payload = excluded.payload
            """)
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, result.source.normalizedKey)
            bind(stmt, 2, result.direction.rawValue)
            bind(stmt, 3, result.source)
            bind(stmt, 4, result.translation)
            bind(stmt, 5, try encode(result))
            sqlite3_bind_double(stmt, 6, Date().timeIntervalSince1970)
            try step(stmt)
            return try idOf(result)!
        }
    }

    public func delete(id: Int64) throws {
        try withLock {
            let stmt = try prepare("DELETE FROM words WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            try step(stmt)
        }
    }

    public func isSaved(_ result: TranslationResult) -> Bool {
        (try? withLock { try idOf(result) }) != nil
    }

    public func savedID(for result: TranslationResult) -> Int64? {
        (try? withLock { try idOf(result) }) ?? nil
    }

    public func all(search: String = "") throws -> [SavedWord] {
        try withLock { try list(table: "words", dateColumn: "created_at", search: search, limit: -1) }
    }

    // MARK: - История запросов

    public func recordHistory(_ result: TranslationResult) {
        try? withLock {
            let stmt = try prepare("""
            INSERT INTO history (source_key, direction, translation, payload, used_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(source_key, direction) DO UPDATE SET
                translation = excluded.translation, payload = excluded.payload, used_at = excluded.used_at
            """)
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, result.source.normalizedKey)
            bind(stmt, 2, result.direction.rawValue)
            bind(stmt, 3, result.translation)
            bind(stmt, 4, try encode(result))
            sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
            try step(stmt)
        }
    }

    public func history(search: String = "", limit: Int = 200) throws -> [SavedWord] {
        try withLock { try list(table: "history", dateColumn: "used_at", search: search, limit: limit) }
    }

    public func deleteHistory(id: Int64) throws {
        try withLock {
            let stmt = try prepare("DELETE FROM history WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, id)
            try step(stmt)
        }
    }

    // MARK: - Диалоги о словах

    public func chat(for result: TranslationResult) -> [ChatMessage] {
        (try? withLock {
            let stmt = try prepare("SELECT messages FROM chats WHERE source_key = ? AND direction = ?")
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, result.source.normalizedKey)
            bind(stmt, 2, result.direction.rawValue)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return [] }
            return (try? JSONDecoder().decode([ChatMessage].self, from: Data(column(stmt, 0).utf8))) ?? []
        }) ?? []
    }

    public func saveChat(_ messages: [ChatMessage], for result: TranslationResult) {
        try? withLock {
            if messages.isEmpty {
                let stmt = try prepare("DELETE FROM chats WHERE source_key = ? AND direction = ?")
                defer { sqlite3_finalize(stmt) }
                bind(stmt, 1, result.source.normalizedKey)
                bind(stmt, 2, result.direction.rawValue)
                try step(stmt)
                return
            }
            let stmt = try prepare("INSERT OR REPLACE INTO chats (source_key, direction, messages, updated_at) VALUES (?, ?, ?, ?)")
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, result.source.normalizedKey)
            bind(stmt, 2, result.direction.rawValue)
            bind(stmt, 3, String(decoding: try JSONEncoder().encode(messages), as: UTF8.self))
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
            try step(stmt)
        }
    }

    /// Общий запрос для списков: слово + есть ли диалог + сохранено ли.
    private func list(table: String, dateColumn: String, search: String, limit: Int) throws -> [SavedWord] {
        let query = search.normalizedKey
        let stmt = try prepare("""
        SELECT t.id, t.payload, t.\(dateColumn),
               EXISTS(SELECT 1 FROM chats c WHERE c.source_key = t.source_key AND c.direction = t.direction),
               EXISTS(SELECT 1 FROM words w WHERE w.source_key = t.source_key AND w.direction = t.direction)
        FROM \(table) t
        WHERE ? = '' OR t.source_key LIKE ? OR lower(t.translation) LIKE ?
        ORDER BY t.\(dateColumn) DESC
        LIMIT ?
        """)
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, query)
        bind(stmt, 2, "%\(query)%")
        bind(stmt, 3, "%\(query)%")
        sqlite3_bind_int(stmt, 4, Int32(limit))
        var rows: [SavedWord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let result = decode(column(stmt, 1)) else { continue }
            rows.append(SavedWord(
                id: sqlite3_column_int64(stmt, 0),
                result: result,
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                hasChat: sqlite3_column_int(stmt, 3) != 0,
                isSaved: sqlite3_column_int(stmt, 4) != 0
            ))
        }
        return rows
    }

    // MARK: - Кэш переводов

    public func cached(_ text: String, direction: Direction) -> TranslationResult? {
        try? withLock {
            let stmt = try prepare("SELECT payload FROM cache WHERE source_key = ? AND direction = ?")
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, text.normalizedKey)
            bind(stmt, 2, direction.rawValue)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return decode(column(stmt, 0))
        }
    }

    public func cache(_ result: TranslationResult) {
        try? withLock {
            let stmt = try prepare("INSERT OR REPLACE INTO cache (source_key, direction, payload, created_at) VALUES (?, ?, ?, ?)")
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, result.source.normalizedKey)
            bind(stmt, 2, result.direction.rawValue)
            bind(stmt, 3, try encode(result))
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
            try step(stmt)
        }
    }

    // MARK: - SQLite helpers

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func idOf(_ result: TranslationResult) throws -> Int64? {
        let stmt = try prepare("SELECT id FROM words WHERE source_key = ? AND direction = ?")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, result.source.normalizedKey)
        bind(stmt, 2, result.direction.rawValue)
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : nil
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw lastError() }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
        return stmt
    }

    private func step(_ stmt: OpaquePointer?) throws {
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
    }

    private func bind(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
    }

    private func column(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let text = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: text)
    }

    private func encode(_ result: TranslationResult) throws -> String {
        String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
    }

    private func decode(_ payload: String) -> TranslationResult? {
        try? JSONDecoder().decode(TranslationResult.self, from: Data(payload.utf8))
    }

    private func lastError() -> Error {
        TranslateError.badResponse("SQLite: " + String(cString: sqlite3_errmsg(db)))
    }
}
