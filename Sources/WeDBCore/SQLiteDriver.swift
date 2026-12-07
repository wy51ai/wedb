import Foundation
import SQLite3

public final class SQLiteDriver: SQLDatabaseDriver, @unchecked Sendable {
    public let config: ConnectionConfig
    public let dialect: SQLDialect = .sqlite

    private let queue = DispatchQueue(label: "dev.wyai.wedb.sqlite")
    private let stateLock = NSLock()
    private var handle: OpaquePointer?

    public init(config: ConnectionConfig) {
        self.config = config
    }

    deinit {
        if let h = handle { sqlite3_close_v2(h) }
    }

    private func resolvedPath() throws -> String {
        let raw = config.database.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            throw DatabaseError(L("Please specify a SQLite database file path"))
        }
        if raw == ":memory:" { return raw }
        return (raw as NSString).expandingTildeInPath
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do { cont.resume(returning: try work()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    private func ensureOpenSync() throws -> OpaquePointer {
        if let h = stateLock.withLock({ handle }) { return h }
        let path = try resolvedPath()
        if config.readOnly && path != ":memory:" && !FileManager.default.fileExists(atPath: path) {
            throw DatabaseError(L("Database file not found: {0}", path))
        }
        let flags: Int32 = config.readOnly
            ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
            : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX)
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let msg = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let db { sqlite3_close_v2(db) }
            throw DatabaseError(msg)
        }
        stateLock.withLock { handle = db }
        _ = try? execRawSync(db, "PRAGMA foreign_keys = ON")
        _ = try? execRawSync(db, "PRAGMA busy_timeout = 5000")
        if config.readOnly {
            _ = try? execRawSync(db, "PRAGMA query_only = ON")
        }
        return db
    }

    public func connect() async throws {
        _ = try await onQueue { [self] in
            _ = try self.ensureOpenSync()
        }
    }

    public func disconnect() async {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                let h = self.stateLock.withLock { () -> OpaquePointer? in
                    let cur = self.handle
                    self.handle = nil
                    return cur
                }
                if let h { sqlite3_close_v2(h) }
                cont.resume()
            }
        }
    }

    public func cancelRunningQuery() async {
        if let h = stateLock.withLock({ handle }) {
            sqlite3_interrupt(h)
        }
    }

    // MARK: - Low-level execution

    private struct RawResult: Sendable {
        var columns: [ResultColumn]
        var rows: [[String?]]
        var affected: Int?
        var truncated: Bool
    }

    private func execRawSync(_ db: OpaquePointer, _ sql: String, maxRows: Int = Int.max) throws -> RawResult {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK else {
            throw DatabaseError(Self.lastError(db))
        }
        guard let stmt else {
            return RawResult(columns: [], rows: [], affected: nil, truncated: false)
        }
        defer { sqlite3_finalize(stmt) }

        let colCount = Int(sqlite3_column_count(stmt))
        var columns: [ResultColumn] = []
        columns.reserveCapacity(colCount)
        for i in 0..<colCount {
            let idx = Int32(i)
            let name = sqlite3_column_name(stmt, idx).map { String(cString: $0) } ?? "col\(i)"
            let decl = sqlite3_column_decltype(stmt, idx).map { String(cString: $0) } ?? ""
            columns.append(ResultColumn(name: name, typeName: decl))
        }

        var rows: [[String?]] = []
        var truncated = false
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                if rows.count >= maxRows {
                    truncated = true
                    break
                }
                var row: [String?] = []
                row.reserveCapacity(colCount)
                for i in 0..<colCount {
                    row.append(Self.cell(stmt, index: Int32(i)))
                }
                rows.append(row)
            } else if step == SQLITE_DONE {
                break
            } else {
                throw DatabaseError(Self.lastError(db))
            }
        }

        let affected: Int? = colCount == 0 ? Int(sqlite3_changes(db)) : nil
        return RawResult(columns: columns, rows: rows, affected: affected, truncated: truncated)
    }

    private static func cell(_ stmt: OpaquePointer, index: Int32) -> String? {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_NULL:
            return nil
        case SQLITE_INTEGER:
            return String(sqlite3_column_int64(stmt, index))
        case SQLITE_FLOAT:
            let d = sqlite3_column_double(stmt, index)
            return d.isNaN ? "NaN" : (d.isInfinite ? (d > 0 ? "Infinity" : "-Infinity") : "\(d)")
        case SQLITE_TEXT:
            guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
            let len = Int(sqlite3_column_bytes(stmt, index))
            return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
        case SQLITE_BLOB:
            let len = Int(sqlite3_column_bytes(stmt, index))
            guard len > 0, let ptr = sqlite3_column_blob(stmt, index) else { return "X''" }
            let bytes = UnsafeRawBufferPointer(start: ptr, count: len)
            return "X'" + bytes.map { String(format: "%02X", $0) }.joined() + "'"
        default:
            return nil
        }
    }

    private static func lastError(_ db: OpaquePointer) -> String {
        sqlite3_errmsg(db).map { String(cString: $0) } ?? L("Unknown error")
    }

    private func rows(_ sql: String) async throws -> [[String?]] {
        try await onQueue { [self] in
            let db = try self.ensureOpenSync()
            return try self.execRawSync(db, sql).rows
        }
    }

    // MARK: - Metadata

    public func serverVersion() async throws -> String {
        "SQLite " + String(cString: sqlite3_libversion())
    }

    public func databases() async throws -> [String] {
        let r = try await rows("PRAGMA database_list")
        let names = r.compactMap { $0.count > 1 ? $0[1] : nil }
        return names.isEmpty ? ["main"] : names
    }

    public func schemas(in database: String) async throws -> [String] { [] }

    public func objects(in database: String, schema: String?) async throws -> [DBObject] {
        let master = (database.isEmpty || database == "main") ? "sqlite_master" : "\(dialect.quoteIdentifier(database)).sqlite_master"
        let r = try await rows("""
            SELECT name, type FROM \(master)
            WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'
            ORDER BY name
            """)
        return r.map { row in
            DBObject(name: row[0] ?? "", kind: row[1] == "view" ? .view : .table)
        }
    }

    public func structure(of table: TableRef) async throws -> TableStructure {
        try await onQueue { [self] in
            let db = try self.ensureOpenSync()
            let prefix = (table.database.isEmpty || table.database == "main") ? "" : "\(self.dialect.quoteIdentifier(table.database))."
            let qName = self.dialect.quoteIdentifier(table.name)

            let colRows = try self.execRawSync(db, "PRAGMA \(prefix)table_info(\(qName))").rows
            var pkPairs: [(order: Int, name: String)] = []
            let columns: [ColumnInfo] = colRows.map { r in
                let name = r[1] ?? ""
                let pkOrd = Int(r[5] ?? "0") ?? 0
                if pkOrd > 0 { pkPairs.append((pkOrd, name)) }
                return ColumnInfo(
                    name: name,
                    dataType: r[2] ?? "",
                    nullable: (r[3] ?? "0") == "0" && pkOrd == 0,
                    defaultValue: r[4],
                    isPrimaryKey: pkOrd > 0
                )
            }
            let orderedPK = pkPairs.sorted { $0.order < $1.order }.map(\.name)

            let master = "\(prefix)sqlite_master"
            let ddlRows = try self.execRawSync(db, "SELECT type, name, sql FROM \(master) WHERE tbl_name = \(self.dialect.literal(table.name)) AND sql IS NOT NULL ORDER BY (type = 'index'), name").rows
            var indexDDLMap: [String: String] = [:]
            var ddlParts: [String] = []
            for r in ddlRows {
                if let sql = r[2], !sql.isEmpty {
                    ddlParts.append(sql.hasSuffix(";") ? sql : sql + ";")
                    if r[0] == "index", let idxName = r[1] {
                        indexDDLMap[idxName] = sql
                    }
                }
            }

            let idxList = try self.execRawSync(db, "PRAGMA \(prefix)index_list(\(qName))").rows
            var indexes: [IndexInfo] = []
            var hasPrimaryIndex = false
            for idx in idxList {
                let idxName = idx[1] ?? ""
                let unique = (idx[2] ?? "0") == "1"
                let origin = idx[3] ?? ""
                let isPrimary = origin == "pk"
                if isPrimary { hasPrimaryIndex = true }
                let infoRows = try self.execRawSync(db, "PRAGMA \(prefix)index_info(\(self.dialect.quoteIdentifier(idxName)))").rows
                let cols = infoRows.compactMap { $0.count > 2 ? $0[2] : nil }
                indexes.append(IndexInfo(
                    name: idxName,
                    columns: cols,
                    isUnique: unique || isPrimary,
                    isPrimary: isPrimary,
                    definition: indexDDLMap[idxName] ?? (origin == "u" ? "UNIQUE" : (isPrimary ? "PRIMARY KEY" : "")),
                    isConstraint: origin == "pk" || origin == "u"
                ))
            }
            if !orderedPK.isEmpty && !hasPrimaryIndex {
                indexes.insert(IndexInfo(name: "PRIMARY", columns: orderedPK, isUnique: true, isPrimary: true, definition: "PRIMARY KEY", isConstraint: true), at: 0)
            }

            let fkRows = try self.execRawSync(db, "PRAGMA \(prefix)foreign_key_list(\(qName))").rows
            var fkGroups: [Int: [[String?]]] = [:]
            for r in fkRows {
                let id = Int(r[0] ?? "0") ?? 0
                fkGroups[id, default: []].append(r)
            }
            let fks: [ForeignKeyInfo] = fkGroups.keys.sorted().compactMap { id in
                guard let group = fkGroups[id]?.sorted(by: { (Int($0[1] ?? "0") ?? 0) < (Int($1[1] ?? "0") ?? 0) }),
                      let first = group.first else { return nil }
                let cols = group.compactMap { $0[3] }
                let refCols = group.compactMap { $0[4] }
                let refTable = first[2] ?? ""
                return ForeignKeyInfo(
                    name: "fk_\(table.name)_\(id)",
                    columns: cols,
                    referencedTable: refTable,
                    referencedColumns: refCols,
                    onUpdate: first[5] ?? "NO ACTION",
                    onDelete: first[6] ?? "NO ACTION"
                )
            }

            return TableStructure(columns: columns, indexes: indexes, foreignKeys: fks, ddl: ddlParts.joined(separator: "\n\n"))
        }
    }

    // MARK: - Data & Queries

    public func fetch(_ table: TableRef, page: PageRequest) async throws -> QueryResult {
        let sql = dialect.selectPage(table, page: page)
        let (raw, elapsed) = try await measure {
            try await onQueue { [self] in
                let db = try self.ensureOpenSync()
                return try self.execRawSync(db, sql)
            }
        }
        return QueryResult(statement: sql, columns: raw.columns, rows: raw.rows, duration: elapsed)
    }

    public func count(_ table: TableRef, filter: String) async throws -> Int {
        let r = try await rows(dialect.countQuery(table, filter: filter))
        return r.first?.first.flatMap { $0 }.flatMap { Int($0) } ?? 0
    }

    public func execute(_ text: String, database: String?, schema: String?, maxRows: Int) async throws -> [QueryResult] {
        let statements = SQLSplitter.split(text, dialect: .sqlite)
        guard !statements.isEmpty else { return [] }
        return try await onQueue { [self] in
            let db = try self.ensureOpenSync()
            var results: [QueryResult] = []
            for statement in statements {
                let start = DispatchTime.now().uptimeNanoseconds
                do {
                    let raw = try self.execRawSync(db, statement, maxRows: maxRows)
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
                    results.append(QueryResult(
                        statement: statement,
                        columns: raw.columns,
                        rows: raw.rows,
                        affectedRows: raw.affected,
                        message: raw.columns.isEmpty ? "OK" : nil,
                        duration: elapsed,
                        isTruncated: raw.truncated
                    ))
                } catch {
                    throw ScriptError(results: results, statement: statement, underlying: error)
                }
            }
            return results
        }
    }

    public func runInTransaction(_ statements: [String], database: String?) async throws -> Int {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        guard !statements.isEmpty else { return 0 }
        return try await onQueue { [self] in
            let db = try self.ensureOpenSync()
            _ = try self.execRawSync(db, "BEGIN IMMEDIATE")
            var total = 0
            do {
                for s in statements {
                    let r = try self.execRawSync(db, s)
                    total += r.affected ?? 0
                }
                _ = try self.execRawSync(db, "COMMIT")
                return total
            } catch {
                _ = try? self.execRawSync(db, "ROLLBACK")
                throw error
            }
        }
    }

    public func applyDDL(_ statements: [String], database: String?) async throws {
        _ = try await runInTransaction(statements, database: database)
    }

    // MARK: - DDL & Activity

    public func truncate(_ table: TableRef) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        _ = try await rows("DELETE FROM \(dialect.qualifiedName(table))")
    }

    public func drop(_ table: TableRef) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        let kw = table.kind.isView ? "VIEW" : "TABLE"
        _ = try await rows("DROP \(kw) \(dialect.qualifiedName(table))")
    }

    public func createDatabase(_ name: String) async throws {
        throw DatabaseError(L("SQLite databases are files on disk; create a new SQLite connection instead."))
    }

    public func dropDatabase(_ name: String) async throws {
        throw DatabaseError(L("SQLite databases are files on disk; remove the file directly."))
    }

    public func processList() async throws -> QueryResult {
        try await onQueue { [self] in
            let db = try self.ensureOpenSync()
            let dbs = try self.execRawSync(db, "PRAGMA database_list").rows
            let journal = (try? self.execRawSync(db, "PRAGMA journal_mode").rows.first?.first ?? nil) ?? ""
            let fk = (try? self.execRawSync(db, "PRAGMA foreign_keys").rows.first?.first ?? nil) ?? ""
            let pages = (try? self.execRawSync(db, "PRAGMA page_count").rows.first?.first ?? nil) ?? ""
            let pageSize = (try? self.execRawSync(db, "PRAGMA page_size").rows.first?.first ?? nil) ?? ""
            let cols = [
                ResultColumn(name: "database", typeName: "text"),
                ResultColumn(name: "file", typeName: "text"),
                ResultColumn(name: "journal_mode", typeName: "text"),
                ResultColumn(name: "foreign_keys", typeName: "text"),
                ResultColumn(name: "pages", typeName: "int"),
                ResultColumn(name: "page_size", typeName: "int"),
            ]
            let rows: [[String?]] = dbs.map { r in
                [r.count > 1 ? r[1] : nil, r.count > 2 ? r[2] : nil, journal, fk, pages, pageSize]
            }
            return QueryResult(statement: "PRAGMA database_list", columns: cols, rows: rows)
        }
    }

    public func killProcess(_ id: String) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        throw DatabaseError(L("SQLite runs embedded in-process and has no remote sessions to terminate."))
    }

    // MARK: - Backup & Restore

    /// Uses SQLite's online backup API for an atomic, WAL-safe binary copy.
    public func binaryBackup(
        to destinationURL: URL,
        database: String = "main",
        isCancelled: @escaping @Sendable () -> Bool = { false },
        onProgress: (@Sendable (_ completedPages: Int, _ totalPages: Int) -> Void)? = nil
    ) async throws {
        let dbName = database.isEmpty ? "main" : database
        try await onQueue { [self] in
            let srcDB = try self.ensureOpenSync()
            var destDB: OpaquePointer?
            let openRC = sqlite3_open_v2(destinationURL.path, &destDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
            guard openRC == SQLITE_OK, let destDB else {
                let msg = destDB.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "SQLite error \(openRC)"
                if let destDB { sqlite3_close_v2(destDB) }
                throw DatabaseError(msg)
            }
            defer { sqlite3_close_v2(destDB) }

            guard let backup = sqlite3_backup_init(destDB, "main", srcDB, dbName) else {
                throw DatabaseError(Self.lastError(destDB))
            }
            var stepRC: Int32 = SQLITE_OK
            repeat {
                if isCancelled() {
                    _ = sqlite3_backup_finish(backup)
                    throw CancellationError()
                }
                stepRC = sqlite3_backup_step(backup, 256)
                let total = Int(sqlite3_backup_pagecount(backup))
                let remaining = Int(sqlite3_backup_remaining(backup))
                onProgress?(max(0, total - remaining), max(1, total))
                if stepRC == SQLITE_BUSY || stepRC == SQLITE_LOCKED {
                    sqlite3_sleep(50)
                }
            } while stepRC == SQLITE_OK || stepRC == SQLITE_BUSY || stepRC == SQLITE_LOCKED

            let finishRC = sqlite3_backup_finish(backup)
            guard stepRC == SQLITE_DONE && finishRC == SQLITE_OK else {
                throw DatabaseError(Self.lastError(destDB))
            }
        }
    }

    /// Restores a SQLite binary backup file directly into the live database using the online backup API.
    public func binaryRestore(
        from sourceURL: URL,
        database: String = "main",
        isCancelled: @escaping @Sendable () -> Bool = { false },
        onProgress: (@Sendable (_ completedPages: Int, _ totalPages: Int) -> Void)? = nil
    ) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        guard Self.isSQLiteFile(sourceURL) else {
            throw DatabaseError(L("The selected file is not a valid SQLite database file"))
        }
        let dbName = database.isEmpty ? "main" : database
        try await onQueue { [self] in
            let destDB = try self.ensureOpenSync()
            var srcDB: OpaquePointer?
            let openRC = sqlite3_open_v2(sourceURL.path, &srcDB, SQLITE_OPEN_READONLY, nil)
            guard openRC == SQLITE_OK, let srcDB else {
                let msg = srcDB.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "SQLite error \(openRC)"
                if let srcDB { sqlite3_close_v2(srcDB) }
                throw DatabaseError(msg)
            }
            defer { sqlite3_close_v2(srcDB) }

            guard let backup = sqlite3_backup_init(destDB, dbName, srcDB, "main") else {
                throw DatabaseError(Self.lastError(destDB))
            }
            var stepRC: Int32 = SQLITE_OK
            repeat {
                if isCancelled() {
                    _ = sqlite3_backup_finish(backup)
                    throw CancellationError()
                }
                stepRC = sqlite3_backup_step(backup, 256)
                let total = Int(sqlite3_backup_pagecount(backup))
                let remaining = Int(sqlite3_backup_remaining(backup))
                onProgress?(max(0, total - remaining), max(1, total))
                if stepRC == SQLITE_BUSY || stepRC == SQLITE_LOCKED {
                    sqlite3_sleep(50)
                }
            } while stepRC == SQLITE_OK || stepRC == SQLITE_BUSY || stepRC == SQLITE_LOCKED

            let finishRC = sqlite3_backup_finish(backup)
            guard stepRC == SQLITE_DONE && finishRC == SQLITE_OK else {
                throw DatabaseError(Self.lastError(destDB))
            }
        }
    }

    public static func isSQLiteFile(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let header = (try? fh.read(upToCount: 16)) ?? Data()
        return header == Data("SQLite format 3\0".utf8)
    }

    /// Uses SQLite's built-in `quote()` function so BLOBs, NULLs, numbers, and strings dump with exact SQLite syntax.
    public func quotedRows(of table: TableRef, columns: [String], offset: Int, limit: Int) async throws -> [[String]] {
        guard !columns.isEmpty else { return [] }
        let selectList = columns.map { "quote(\(dialect.quoteIdentifier($0)))" }.joined(separator: ", ")
        let sql = "SELECT \(selectList) FROM \(dialect.qualifiedName(table)) LIMIT \(limit) OFFSET \(offset)"
        let raw = try await rows(sql)
        return raw.map { row in row.map { $0 ?? "NULL" } }
    }

    public func triggers(in database: String) async throws -> [String] {
        let master = (database.isEmpty || database == "main") ? "sqlite_master" : "\(dialect.quoteIdentifier(database)).sqlite_master"
        let r = try await rows("SELECT sql FROM \(master) WHERE type = 'trigger' AND sql IS NOT NULL ORDER BY name")
        return r.compactMap { row -> String? in
            guard let sql = row.first ?? nil, !sql.isEmpty else { return nil }
            return sql.hasSuffix(";") ? sql : sql + ";"
        }
    }
}
