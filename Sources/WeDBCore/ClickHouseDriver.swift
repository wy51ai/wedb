import Foundation

public final class ClickHouseDriver: SQLDatabaseDriver, @unchecked Sendable {
    public let config: ConnectionConfig
    public let dialect: SQLDialect = .clickhouse

    private let transport: HTTPTransport
    private let stateLock = NSLock()
    private var runningQueryID: String?

    public init(config: ConnectionConfig) {
        self.config = config
        self.transport = HTTPTransport(sslMode: config.sslMode, timeoutSeconds: config.connectTimeout)
    }

    private func buildRequest(sql: String, database: String?, queryID: String? = nil, maxRows: Int? = nil, forceReadOnly: Bool = false) throws -> URLRequest {
        let scheme = config.sslMode == .disable ? "http" : "https"
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = config.host
        comps.port = config.port
        comps.path = "/"
        var items: [URLQueryItem] = [
            URLQueryItem(name: "default_format", value: "JSONCompact"),
            URLQueryItem(name: "wait_end_of_query", value: "1"),
        ]
        let db = (database?.isEmpty == false ? database! : config.effectiveDatabase)
        if !db.isEmpty {
            items.append(URLQueryItem(name: "database", value: db))
        }
        if let queryID {
            items.append(URLQueryItem(name: "query_id", value: queryID))
        }
        if config.readOnly || forceReadOnly {
            items.append(URLQueryItem(name: "readonly", value: "1"))
        }
        if let maxRows, maxRows < Int.max {
            items.append(URLQueryItem(name: "max_result_rows", value: String(maxRows)))
            items.append(URLQueryItem(name: "result_overflow_mode", value: "break"))
        }
        comps.queryItems = items
        guard let url = comps.url else {
            throw DatabaseError(L("Invalid server address"))
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = Data(sql.utf8)
        req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if !config.username.isEmpty {
            req.setValue(config.username, forHTTPHeaderField: "X-ClickHouse-User")
        }
        if !config.password.isEmpty {
            req.setValue(config.password, forHTTPHeaderField: "X-ClickHouse-Key")
        }
        return req
    }

    static func parseJSONCompact(_ data: Data, statement: String, duration: TimeInterval, summaryHeader: String?, maxRows: Int = Int.max) throws -> QueryResult {
        if data.isEmpty {
            var affected: Int?
            if let summaryHeader,
               let summaryData = summaryHeader.data(using: .utf8),
               let summary = try? JSONSerialization.jsonObject(with: summaryData) as? [String: Any],
               let written = summary["written_rows"] {
                affected = Int("\(written)")
            }
            return QueryResult(statement: statement, affectedRows: affected, message: "OK", duration: duration)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                return QueryResult(statement: statement, message: "OK", duration: duration)
            }
            return QueryResult(statement: statement, columns: [ResultColumn(name: "result", typeName: "String")], rows: [[text]], duration: duration)
        }
        let meta = obj["meta"] as? [[String: Any]] ?? []
        let columns = meta.map {
            ResultColumn(name: $0["name"] as? String ?? "", typeName: $0["type"] as? String ?? "")
        }
        let rawData = obj["data"] as? [[Any]] ?? []
        var rows: [[String?]] = []
        rows.reserveCapacity(min(rawData.count, maxRows))
        var truncated = false
        for rawRow in rawData {
            if rows.count >= maxRows {
                truncated = true
                break
            }
            rows.append(rawRow.map(HTTPTransport.jsonCell))
        }
        if let beforeLimit = obj["rows_before_limit_at_least"] as? Int, beforeLimit > rows.count, rows.count >= maxRows {
            truncated = true
        }
        return QueryResult(statement: statement, columns: columns, rows: rows, duration: duration, isTruncated: truncated)
    }

    private func runSingle(_ sql: String, database: String?, maxRows: Int = Int.max, trackQueryID: Bool = false) async throws -> QueryResult {
        let qid = trackQueryID ? "wedb-\(UUID().uuidString)" : nil
        if let qid { stateLock.withLock { runningQueryID = qid } }
        defer { if qid != nil { stateLock.withLock { runningQueryID = nil } } }

        let req = try buildRequest(sql: sql, database: database, queryID: qid, maxRows: maxRows < Int.max ? maxRows : nil)
        let ((data, http), elapsed) = try await measure { try await transport.send(req) }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw DatabaseError(body.isEmpty ? "HTTP \(http.statusCode)" : body)
        }
        let summaryHeader = http.value(forHTTPHeaderField: "X-ClickHouse-Summary")
        return try Self.parseJSONCompact(data, statement: sql, duration: elapsed, summaryHeader: summaryHeader, maxRows: maxRows)
    }

    private func rows(_ sql: String, database: String? = nil) async throws -> [[String?]] {
        try await runSingle(sql, database: database).rows
    }

    // MARK: - Connection

    public func connect() async throws {
        _ = try await rows("SELECT 1")
    }

    public func disconnect() async {
        transport.invalidate()
    }

    public func cancelRunningQuery() async {
        guard let qid = stateLock.withLock({ runningQueryID }) else { return }
        _ = try? await runSingle("KILL QUERY WHERE query_id = \(dialect.literal(qid))", database: nil)
    }

    // MARK: - Metadata

    public func serverVersion() async throws -> String {
        let v = try await rows("SELECT version()").first?.first ?? nil
        return "ClickHouse \(v ?? "")"
    }

    public func databases() async throws -> [String] {
        try await rows("SELECT name FROM system.databases ORDER BY name").compactMap { $0.first ?? nil }
    }

    public func schemas(in database: String) async throws -> [String] { [] }

    public func objects(in database: String, schema: String?) async throws -> [DBObject] {
        let r = try await rows("""
            SELECT name, engine, comment, total_rows
            FROM system.tables
            WHERE database = \(dialect.literal(database))
            ORDER BY name
            """, database: database)
        return r.map { row in
            let engine = row[1] ?? ""
            let kind: DBObjectKind
            if engine == "MaterializedView" { kind = .materializedView }
            else if engine == "View" || engine == "LiveView" { kind = .view }
            else { kind = .table }
            return DBObject(
                name: row[0] ?? "",
                kind: kind,
                schema: nil,
                comment: (row[2]?.isEmpty ?? true) ? nil : row[2],
                rowEstimate: row[3].flatMap { Int($0) }
            )
        }
    }

    public func structure(of table: TableRef) async throws -> TableStructure {
        let dbLit = dialect.literal(table.database)
        let tblLit = dialect.literal(table.name)
        let colRows = try await rows("""
            SELECT name, type, default_kind, default_expression, comment, is_in_primary_key, is_in_sorting_key
            FROM system.columns
            WHERE database = \(dbLit) AND table = \(tblLit)
            ORDER BY position
            """, database: table.database)
        var pkCols: [String] = []
        var sortCols: [String] = []
        let columns: [ColumnInfo] = colRows.map { r in
            let name = r[0] ?? ""
            let type = r[1] ?? ""
            let defKind = r[2] ?? ""
            let defExpr = r[3]
            let isPK = r[5] == "1"
            let isSort = r[6] == "1"
            if isPK { pkCols.append(name) }
            if isSort { sortCols.append(name) }
            var extraParts: [String] = []
            if !defKind.isEmpty { extraParts.append(defKind) }
            if isSort { extraParts.append("ORDER BY") }
            return ColumnInfo(
                name: name,
                dataType: type,
                nullable: type.hasPrefix("Nullable("),
                defaultValue: (defExpr?.isEmpty ?? true) ? nil : defExpr,
                isPrimaryKey: isPK,
                extra: extraParts.joined(separator: " · "),
                comment: r[4] ?? ""
            )
        }

        var indexes: [IndexInfo] = []
        if !pkCols.isEmpty {
            indexes.append(IndexInfo(name: "PRIMARY", columns: pkCols, isUnique: false, isPrimary: true, definition: "PRIMARY KEY (\(pkCols.joined(separator: ", ")))"))
        } else if !sortCols.isEmpty {
            indexes.append(IndexInfo(name: "ORDER BY", columns: sortCols, isUnique: false, isPrimary: true, definition: "ORDER BY (\(sortCols.joined(separator: ", ")))"))
        }
        if let skipRows = try? await rows("""
            SELECT name, expr, type_full
            FROM system.data_skipping_indices
            WHERE database = \(dbLit) AND table = \(tblLit)
            ORDER BY name
            """, database: table.database) {
            for r in skipRows {
                indexes.append(IndexInfo(
                    name: r[0] ?? "",
                    columns: [r[1] ?? ""],
                    isUnique: false,
                    isPrimary: false,
                    definition: r[2] ?? ""
                ))
            }
        }

        var ddl = (try? await rows("SHOW CREATE TABLE \(dialect.qualifiedName(table))", database: table.database).first?.first ?? nil) ?? ""
        if !ddl.isEmpty && !ddl.hasSuffix(";") { ddl += ";" }
        return TableStructure(columns: columns, indexes: indexes, foreignKeys: [], ddl: ddl)
    }

    // MARK: - Data & Queries

    public func fetch(_ table: TableRef, page: PageRequest) async throws -> QueryResult {
        let sql = dialect.selectPage(table, page: page)
        return try await runSingle(sql, database: table.database)
    }

    public func count(_ table: TableRef, filter: String) async throws -> Int {
        let r = try await rows(dialect.countQuery(table, filter: filter), database: table.database)
        return r.first?.first.flatMap { $0 }.flatMap { Int($0) } ?? 0
    }

    public func execute(_ text: String, database: String?, schema: String?, maxRows: Int) async throws -> [QueryResult] {
        let statements = SQLSplitter.split(text, dialect: .clickhouse)
        guard !statements.isEmpty else { return [] }
        var currentDB = database
        var results: [QueryResult] = []
        for statement in statements {
            if SQLSplitter.leadingKeyword(statement) == "USE" {
                let dbName = statement.dropFirst(3).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "`;\"")))
                if !dbName.isEmpty { currentDB = dbName }
                results.append(QueryResult(statement: statement, message: L("switched to db {0}", currentDB ?? "")))
                continue
            }
            do {
                let r = try await runSingle(statement, database: currentDB, maxRows: maxRows, trackQueryID: true)
                results.append(r)
            } catch {
                throw ScriptError(results: results, statement: statement, underlying: error)
            }
        }
        return results
    }

    public func runInTransaction(_ statements: [String], database: String?) async throws -> Int {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        var total = 0
        for s in statements {
            let r = try await runSingle(s, database: database)
            total += r.affectedRows ?? 1
        }
        return total
    }

    public func applyDDL(_ statements: [String], database: String?) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        for s in statements {
            _ = try await runSingle(s, database: database)
        }
    }

    // MARK: - DDL & Activity

    public func truncate(_ table: TableRef) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        _ = try await runSingle("TRUNCATE TABLE \(dialect.qualifiedName(table))", database: table.database)
    }

    public func drop(_ table: TableRef) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        let kw = table.kind.isView ? "VIEW" : "TABLE"
        _ = try await runSingle("DROP \(kw) \(dialect.qualifiedName(table))", database: table.database)
    }

    public func createDatabase(_ name: String) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        _ = try await runSingle("CREATE DATABASE \(dialect.quoteIdentifier(name))", database: nil)
    }

    public func dropDatabase(_ name: String) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        _ = try await runSingle("DROP DATABASE \(dialect.quoteIdentifier(name))", database: nil)
    }

    public func processList() async throws -> QueryResult {
        let sql = """
            SELECT query_id, user, address, round(elapsed, 2) AS elapsed_s, read_rows, formatReadableSize(memory_usage) AS memory, query
            FROM system.processes
            ORDER BY elapsed DESC
            """
        return try await runSingle(sql, database: nil)
    }

    public func killProcess(_ id: String) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        _ = try await runSingle("KILL QUERY WHERE query_id = \(dialect.literal(id))", database: nil)
    }
}
