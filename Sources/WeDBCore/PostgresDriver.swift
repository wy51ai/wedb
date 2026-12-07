import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import PostgresNIO

public final class PostgresDriver: SQLDatabaseDriver, @unchecked Sendable {
    public let config: ConnectionConfig
    public let dialect: SQLDialect = .postgres

    private let lock = AsyncLock()
    private let stateLock = NSLock()
    private var connections: [String: PostgresConnection] = [:]
    private var backendPIDs: [String: Int32] = [:]
    private var runningDatabase: String?
    private var nextID = 1
    private let logger: Logger = {
        var l = Logger(label: "wedb.postgres")
        l.logLevel = .critical
        return l
    }()

    public init(config: ConnectionConfig) {
        self.config = config
    }

    // MARK: Connection

    private func makeConfiguration(database: String) throws -> PostgresConnection.Configuration {
        let tls: PostgresConnection.Configuration.TLS
        switch config.sslMode {
        case .disable:
            tls = .disable
        case .prefer, .require:
            var t = TLSConfiguration.makeClientConfiguration()
            t.certificateVerification = .none
            let ctx = try NIOSSLContext(configuration: t)
            tls = config.sslMode == .prefer ? .prefer(ctx) : .require(ctx)
        case .verifyFull:
            tls = .require(try NIOSSLContext(configuration: .makeClientConfiguration()))
        }
        var c = PostgresConnection.Configuration(
            host: config.host,
            port: config.port,
            username: config.username,
            password: config.password.isEmpty ? nil : config.password,
            database: database,
            tls: tls
        )
        c.options.connectTimeout = .seconds(Int64(max(1, config.connectTimeout)))
        c.options.additionalStartupParameters = [("application_name", "WeDB")]
        return c
    }

    private func openConnection(database: String) async throws -> PostgresConnection {
        let id: Int = stateLock.withLock { nextID += 1; return nextID }
        do {
            let conn = try await PostgresConnection.connect(configuration: makeConfiguration(database: database), id: id, logger: logger)
            if config.readOnly {
                _ = try await conn.query(PostgresQuery(unsafeSQL: "SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY"), logger: logger).get()
            }
            return conn
        } catch {
            throw Self.wrap(error)
        }
    }

    private func connection(for database: String?) async throws -> PostgresConnection {
        let db = (database?.isEmpty == false ? database! : config.effectiveDatabase)
        if let existing = stateLock.withLock({ connections[db] }), !existing.isClosed {
            return existing
        }
        let conn = try await openConnection(database: db)
        let pidRows = try await rawRows(conn, "SELECT pg_backend_pid()")
        stateLock.withLock {
            connections[db] = conn
            backendPIDs[db] = pidRows.first?.first.flatMap { $0 }.flatMap { Int32($0) }
        }
        return conn
    }

    public func connect() async throws {
        _ = try await connection(for: nil)
    }

    public func disconnect() async {
        let all = stateLock.withLock { () -> [PostgresConnection] in
            let c = Array(connections.values)
            connections.removeAll()
            backendPIDs.removeAll()
            return c
        }
        for c in all { try? await c.close() }
    }

    private func closeConnection(database: String) async {
        let conn = stateLock.withLock { () -> PostgresConnection? in
            backendPIDs[database] = nil
            return connections.removeValue(forKey: database)
        }
        try? await conn?.close()
    }

    // MARK: Low-level query

    struct RawResult {
        var columns: [ResultColumn]
        var rows: [[String?]]
        var command: String
        var affected: Int?
        var truncated: Bool
    }

    private static let rowReturningKeywords: Set<String> = ["SELECT", "WITH", "VALUES", "TABLE", "SHOW", "EXPLAIN", "FETCH"]

    /// PostgresRowSequence keeps its RowDescription internal; reading it lets empty results still show their columns.
    private static func columns(of sequence: PostgresRowSequence) -> [ResultColumn] {
        guard let raw = Mirror(reflecting: sequence).children.first(where: { $0.label == "_columns" })?.value as? [Any] else { return [] }
        return raw.compactMap { column in
            let m = Mirror(reflecting: column)
            guard let name = m.children.first(where: { $0.label == "name" })?.value as? String else { return nil }
            let type = m.children.first(where: { $0.label == "dataType" })?.value as? PostgresDataType
            return ResultColumn(name: name, typeName: type.map(PGValueFormatter.typeName) ?? "")
        }
    }

    private func run(_ conn: PostgresConnection, _ sql: String, maxRows: Int = Int.max) async throws -> RawResult {
        if Self.rowReturningKeywords.contains(SQLSplitter.leadingKeyword(sql)) {
            do {
                let sequence = try await conn.query(PostgresQuery(unsafeSQL: sql), logger: logger)
                var columns = Self.columns(of: sequence)
                var rows: [[String?]] = []
                var truncated = false
                for try await row in sequence {
                    if columns.isEmpty {
                        columns = row.map { ResultColumn(name: $0.columnName, typeName: PGValueFormatter.typeName($0.dataType)) }
                    }
                    if rows.count >= maxRows {
                        truncated = true
                        break
                    }
                    rows.append(row.map { PGValueFormatter.string($0) })
                }
                return RawResult(columns: columns, rows: rows, command: "SELECT \(rows.count)", affected: nil, truncated: truncated)
            } catch {
                throw Self.wrap(error)
            }
        }
        final class Box: @unchecked Sendable {
            var columns: [ResultColumn] = []
            var rows: [[String?]] = []
            var truncated = false
        }
        let box = Box()
        do {
            let metadata = try await conn.query(PostgresQuery(unsafeSQL: sql), logger: logger) { row in
                if box.columns.isEmpty {
                    box.columns = row.map { ResultColumn(name: $0.columnName, typeName: PGValueFormatter.typeName($0.dataType)) }
                }
                if box.rows.count >= maxRows {
                    box.truncated = true
                    return
                }
                box.rows.append(row.map { PGValueFormatter.string($0) })
            }.get()
            return RawResult(columns: box.columns, rows: box.rows, command: metadata.command, affected: metadata.rows, truncated: box.truncated)
        } catch {
            throw Self.wrap(error)
        }
    }

    private func rawRows(_ conn: PostgresConnection, _ sql: String) async throws -> [[String?]] {
        try await run(conn, sql).rows
    }

    private func rows(_ sql: String, database: String?) async throws -> [[String?]] {
        try await lock.withLock {
            let conn = try await self.connection(for: database)
            return try await self.rawRows(conn, sql)
        }
    }

    static func wrap(_ error: Error) -> Error {
        if let e = error as? PSQLError {
            if let info = e.serverInfo {
                var detail: [String] = []
                if let d = info[.detail] { detail.append("Detail: \(d)") }
                if let h = info[.hint] { detail.append("Hint: \(h)") }
                if let p = info[.position] { detail.append("Position: \(p)") }
                let msg = [info[.severity], info[.sqlState]].compactMap { $0 }.joined(separator: " ")
                return DatabaseError("\(msg.isEmpty ? "" : msg + ": ")\(info[.message] ?? L("Unknown error"))", detail: detail.joined(separator: "\n"))
            }
            if let underlying = e.underlying {
                return DatabaseError("\(e.code): \(underlying.localizedDescription)", detail: String(describing: underlying))
            }
            return DatabaseError(L("PostgreSQL error: {0}", e.code))
        }
        return error
    }

    // MARK: Metadata

    public func serverVersion() async throws -> String {
        try await rows("SELECT version()", database: nil).first?.first??.description ?? ""
    }

    public func databases() async throws -> [String] {
        try await rows("SELECT datname FROM pg_database WHERE NOT datistemplate AND datallowconn ORDER BY datname", database: nil).compactMap { $0.first ?? nil }
    }

    public func schemas(in database: String) async throws -> [String] {
        let list = try await rows("""
            SELECT nspname FROM pg_namespace
            WHERE nspname NOT LIKE 'pg\\_toast%' AND nspname NOT LIKE 'pg\\_temp\\_%'
            ORDER BY (nspname IN ('pg_catalog','information_schema')), nspname
            """, database: database).compactMap { $0.first ?? nil }
        return list
    }

    public func objects(in database: String, schema: String?) async throws -> [DBObject] {
        let schema = schema ?? "public"
        let r = try await rows("""
            SELECT c.relname, c.relkind::text, obj_description(c.oid, 'pg_class'), c.reltuples::bigint
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = \(dialect.literal(schema)) AND c.relkind IN ('r','p','v','m','f')
            ORDER BY c.relname
            """, database: database)
        return r.map { row in
            let kind: DBObjectKind
            switch row[1] ?? "r" {
            case "v": kind = .view
            case "m": kind = .materializedView
            default: kind = .table
            }
            return DBObject(name: row[0] ?? "", kind: kind, schema: schema, comment: row[2], rowEstimate: row[3].flatMap { Int($0) }.map { max(0, $0) })
        }
    }

    public func structure(of table: TableRef) async throws -> TableStructure {
        let reg = dialect.literal(dialect.qualifiedName(table)) + "::regclass"
        let colRows = try await rows("""
            SELECT a.attname, format_type(a.atttypid, a.atttypmod), NOT a.attnotnull,
                   pg_get_expr(d.adbin, d.adrelid), col_description(a.attrelid, a.attnum),
                   EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = a.attrelid AND i.indisprimary AND a.attnum = ANY(i.indkey)),
                   a.attidentity::text, a.attgenerated::text
            FROM pg_attribute a
            LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE a.attrelid = \(reg) AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """, database: table.database)
        let columns = colRows.map { r -> ColumnInfo in
            var extra = ""
            switch r[6] ?? "" {
            case "a": extra = "GENERATED ALWAYS AS IDENTITY"
            case "d": extra = "GENERATED BY DEFAULT AS IDENTITY"
            default: break
            }
            if r[7] == "s" { extra = "GENERATED ALWAYS AS (\(r[3] ?? "")) STORED" }
            return ColumnInfo(
                name: r[0] ?? "", dataType: r[1] ?? "", nullable: r[2] == "true",
                defaultValue: r[7] == "s" ? nil : r[3], isPrimaryKey: r[5] == "true",
                extra: extra, comment: r[4] ?? ""
            )
        }
        let idxRows = try await rows("""
            SELECT i.relname, ix.indisunique, ix.indisprimary, pg_get_indexdef(ix.indexrelid),
                   array_to_string(ARRAY(SELECT pg_get_indexdef(ix.indexrelid, k + 1, true) FROM generate_subscripts(ix.indkey, 1) k ORDER BY k), chr(31)),
                   EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = ix.indexrelid AND c.contype IN ('p','u','x'))
            FROM pg_index ix JOIN pg_class i ON i.oid = ix.indexrelid
            WHERE ix.indrelid = \(reg)
            ORDER BY ix.indisprimary DESC, i.relname
            """, database: table.database)
        let indexes = idxRows.map {
            IndexInfo(name: $0[0] ?? "", columns: ($0[4] ?? "").components(separatedBy: "\u{1F}"), isUnique: $0[1] == "true", isPrimary: $0[2] == "true", definition: $0[3] ?? "", isConstraint: $0[5] == "true")
        }
        let fkRows = try await rows("""
            SELECT con.conname,
                   array_to_string(ARRAY(SELECT a.attname FROM unnest(con.conkey) WITH ORDINALITY k(n, o) JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.n ORDER BY k.o), chr(31)),
                   con.confrelid::regclass::text,
                   array_to_string(ARRAY(SELECT a.attname FROM unnest(con.confkey) WITH ORDINALITY k(n, o) JOIN pg_attribute a ON a.attrelid = con.confrelid AND a.attnum = k.n ORDER BY k.o), chr(31)),
                   con.confupdtype::text, con.confdeltype::text
            FROM pg_constraint con WHERE con.conrelid = \(reg) AND con.contype = 'f' ORDER BY con.conname
            """, database: table.database)
        func action(_ c: String?) -> String {
            switch c {
            case "r": return "RESTRICT"
            case "c": return "CASCADE"
            case "n": return "SET NULL"
            case "d": return "SET DEFAULT"
            default: return "NO ACTION"
            }
        }
        let fks = fkRows.map {
            ForeignKeyInfo(name: $0[0] ?? "", columns: ($0[1] ?? "").components(separatedBy: "\u{1F}"), referencedTable: $0[2] ?? "",
                           referencedColumns: ($0[3] ?? "").components(separatedBy: "\u{1F}"), onUpdate: action($0[4]), onDelete: action($0[5]))
        }
        let ddl = try await makeDDL(table, reg: reg, columns: columns, indexRows: idxRows)
        return TableStructure(columns: columns, indexes: indexes, foreignKeys: fks, ddl: ddl)
    }

    private func makeDDL(_ table: TableRef, reg: String, columns: [ColumnInfo], indexRows: [[String?]]) async throws -> String {
        let name = dialect.qualifiedName(table)
        if table.kind.isView {
            let def = try await rows("SELECT pg_get_viewdef(\(reg), true)", database: table.database).first?.first ?? nil
            let kw = table.kind == .materializedView ? "CREATE MATERIALIZED VIEW" : "CREATE OR REPLACE VIEW"
            return "\(kw) \(name) AS\n\(def ?? "")"
        }
        var lines = columns.map { c -> String in
            var s = "    \(dialect.quoteIdentifier(c.name)) \(c.dataType)"
            if !c.extra.isEmpty { s += " \(c.extra)" }
            if let d = c.defaultValue, c.extra.isEmpty { s += " DEFAULT \(d)" }
            if !c.nullable { s += " NOT NULL" }
            return s
        }
        let cons = try await rows("SELECT conname, pg_get_constraintdef(oid, true) FROM pg_constraint WHERE conrelid = \(reg) AND contype IN ('p','u','f','c','x') ORDER BY contype = 'p' DESC, conname", database: table.database)
        lines += cons.map { "    CONSTRAINT \(dialect.quoteIdentifier($0[0] ?? "")) \($0[1] ?? "")" }
        var ddl = "CREATE TABLE \(name) (\n" + lines.joined(separator: ",\n") + "\n);"
        for idx in indexRows where idx[5] != "true" {
            ddl += "\n\n\(idx[3] ?? "");"
        }
        if let comment = try await rows("SELECT obj_description(\(reg), 'pg_class')", database: table.database).first?.first ?? nil {
            ddl += "\n\nCOMMENT ON TABLE \(name) IS \(dialect.literal(comment));"
        }
        for c in columns where !c.comment.isEmpty {
            ddl += "\nCOMMENT ON COLUMN \(name).\(dialect.quoteIdentifier(c.name)) IS \(dialect.literal(c.comment));"
        }
        return ddl
    }

    // MARK: Data

    public func fetch(_ table: TableRef, page: PageRequest) async throws -> QueryResult {
        let sql = dialect.selectPage(table, page: page)
        return try await lock.withLock {
            let conn = try await self.connection(for: table.database)
            let (raw, elapsed) = try await measure { try await self.run(conn, sql) }
            return QueryResult(statement: sql, columns: raw.columns, rows: raw.rows, duration: elapsed)
        }
    }

    public func count(_ table: TableRef, filter: String) async throws -> Int {
        let r = try await rows(dialect.countQuery(table, filter: filter), database: table.database)
        return r.first?.first.flatMap { $0 }.flatMap { Int($0) } ?? 0
    }

    public func execute(_ text: String, database: String?, schema: String?, maxRows: Int) async throws -> [QueryResult] {
        let statements = SQLSplitter.split(text, dialect: .postgres)
        guard !statements.isEmpty else { return [] }
        let db = database?.isEmpty == false ? database! : config.effectiveDatabase
        return try await lock.withLock {
            let conn = try await self.connection(for: db)
            if let schema, !schema.isEmpty {
                _ = try await self.run(conn, "SET search_path TO \(self.dialect.quoteIdentifier(schema)), public")
            }
            self.stateLock.withLock { self.runningDatabase = db }
            defer { self.stateLock.withLock { self.runningDatabase = nil } }
            var results: [QueryResult] = []
            for statement in statements {
                do {
                    let (raw, elapsed) = try await measure { try await self.run(conn, statement, maxRows: maxRows) }
                    results.append(QueryResult(
                        statement: statement, columns: raw.columns, rows: raw.rows,
                        affectedRows: raw.affected, message: raw.columns.isEmpty ? raw.command : nil,
                        duration: elapsed, isTruncated: raw.truncated
                    ))
                } catch {
                    throw ScriptError(results: results, statement: statement, underlying: error)
                }
            }
            return results
        }
    }

    public func runInTransaction(_ statements: [String], database: String?) async throws -> Int {
        try await lock.withLock {
            let conn = try await self.connection(for: database)
            _ = try await self.run(conn, "BEGIN")
            var total = 0
            do {
                for s in statements {
                    let r = try await self.run(conn, s)
                    total += r.affected ?? 0
                }
                _ = try await self.run(conn, "COMMIT")
                return total
            } catch {
                _ = try? await self.run(conn, "ROLLBACK")
                throw error
            }
        }
    }

    public func applyDDL(_ statements: [String], database: String?) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        guard !statements.isEmpty else { return }
        _ = try await runInTransaction(statements, database: database)
    }

    public func cancelRunningQuery() async {
        let target: (String, Int32)? = stateLock.withLock {
            guard let db = runningDatabase, let pid = backendPIDs[db] else { return nil }
            return (db, pid)
        }
        guard let (db, pid) = target else { return }
        guard let conn = try? await openConnection(database: db) else { return }
        _ = try? await run(conn, "SELECT pg_cancel_backend(\(pid))")
        try? await conn.close()
    }

    // MARK: DDL

    public func truncate(_ table: TableRef) async throws {
        _ = try await rows("TRUNCATE TABLE \(dialect.qualifiedName(table))", database: table.database)
    }

    public func drop(_ table: TableRef) async throws {
        let kw: String
        switch table.kind {
        case .view: kw = "VIEW"
        case .materializedView: kw = "MATERIALIZED VIEW"
        default: kw = "TABLE"
        }
        _ = try await rows("DROP \(kw) \(dialect.qualifiedName(table))", database: table.database)
    }

    public func createDatabase(_ name: String) async throws {
        _ = try await rows("CREATE DATABASE \(dialect.quoteIdentifier(name))", database: nil)
    }

    public func dropDatabase(_ name: String) async throws {
        await closeConnection(database: name)
        let maintenance = name == config.effectiveDatabase ? "postgres" : config.effectiveDatabase
        _ = try await rows("DROP DATABASE \(dialect.quoteIdentifier(name))", database: maintenance)
    }

    public func processList() async throws -> QueryResult {
        let sql = """
            SELECT pid, usename AS user, datname AS database, client_addr, application_name, state,
                   backend_start, query_start, wait_event_type, wait_event, query
            FROM pg_stat_activity WHERE backend_type = 'client backend' ORDER BY backend_start
            """
        return try await lock.withLock {
            let conn = try await self.connection(for: nil)
            let (raw, elapsed) = try await measure { try await self.run(conn, sql) }
            return QueryResult(statement: sql, columns: raw.columns, rows: raw.rows, duration: elapsed)
        }
    }

    public func killProcess(_ id: String) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        _ = try await rows("SELECT pg_terminate_backend(\(Int(id) ?? -1))", database: nil)
    }
}
