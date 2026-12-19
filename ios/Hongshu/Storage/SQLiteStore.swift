import Foundation
import SQLite3

/// Owned only by ReaderCache. Rollback journaling keeps the data and journal in the
/// protected directory. SQLite scratch tables stay in memory.
final class SQLiteStore {
    private let handle: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &connection,
                                     SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let connection else {
            sqlite3_close_v2(connection)
            throw HubError.storage
        }
        handle = connection
        try execute("PRAGMA temp_store=MEMORY; PRAGMA journal_mode=DELETE; PRAGMA secure_delete=ON;")
        guard try scalar("PRAGMA user_version") <= 1 else { throw HubError.storage }
        try execute("""
            CREATE TABLE IF NOT EXISTS state(key INTEGER PRIMARY KEY, value BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS messages(id INTEGER PRIMARY KEY, value BLOB NOT NULL);
            PRAGMA user_version=1;
            """)
    }

    deinit { sqlite3_close_v2(handle) }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw HubError.storage }
    }

    func transaction(_ apply: () throws -> Void) throws {
        try Task.checkCancellation()
        try execute("BEGIN IMMEDIATE")
        do {
            try apply()
            try Task.checkCancellation()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw HubError.storage
        }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    func scalar(_ sql: String) throws -> Int64 {
        try withStatement(sql) { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { throw HubError.storage }
            return sqlite3_column_int64(statement, 0)
        }
    }

    private func read<T: Decodable>(from statement: OpaquePointer) throws -> T {
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count > 0, let pointer = sqlite3_column_blob(statement, 0),
              let decoded = try? JSONDecoder().decode(T.self, from: Data(bytes: pointer, count: count))
        else { throw HubError.storage }
        return decoded
    }

    private func select<T: Decodable>(_ sql: String, key: Int64) throws -> T? {
        try withStatement(sql) { statement in
            guard sqlite3_bind_int64(statement, 1, key) == SQLITE_OK else { throw HubError.storage }
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW: return try read(from: statement)
            default: throw HubError.storage
            }
        }
    }

    private func upsert(_ sql: String, key: Int64, value: some Encodable) throws {
        let data = try JSONEncoder().encode(value)
        try withStatement(sql) { statement in
            guard sqlite3_bind_int64(statement, 1, key) == SQLITE_OK else { throw HubError.storage }
            let bound = data.withUnsafeBytes {
                sqlite3_bind_blob64(statement, 2, $0.baseAddress, UInt64($0.count), Self.transient)
            }
            guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { throw HubError.storage }
        }
    }

    enum Key: Int64 { case checkpoint, metadata, reads }

    func get<T: Decodable>(_ key: Key) throws -> T? {
        try select("SELECT value FROM state WHERE key=?", key: key.rawValue)
    }

    func put(_ key: Key, value: some Encodable) throws {
        try upsert("INSERT OR REPLACE INTO state(key,value) VALUES(?,?)", key: key.rawValue, value: value)
    }

    func message(id: Int64) throws -> Message? {
        try select("SELECT value FROM messages WHERE id=?", key: id)
    }

    func save(_ message: Message) throws {
        try upsert("INSERT OR REPLACE INTO messages(id,value) VALUES(?,?)", key: message.id, value: message)
    }

    func messages() throws -> [Message] {
        try withStatement("SELECT value FROM messages ORDER BY id DESC") { statement in
            var results = [Message]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return results
                case SQLITE_ROW: results.append(try read(from: statement))
                default: throw HubError.storage
                }
            }
        }
    }

    func enforceLimits() throws {
        try execute("""
            DELETE FROM messages WHERE id IN (
                SELECT id FROM (
                    SELECT id, row_number() OVER (ORDER BY id DESC) AS position,
                        sum(length(value)) OVER (ORDER BY id DESC) AS bytes
                    FROM messages
                ) WHERE position>500 OR bytes>16777216
            )
            """)
    }
}
