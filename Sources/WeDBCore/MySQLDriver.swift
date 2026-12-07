import Foundation
import Logging
import MySQLNIO
import NIOCore
import NIOPosix
import NIOSSL

/// COM_QUERY over the text protocol that keeps column metadata, affected rows and stops collecting after `maxRows`.
final class MySQLTextQuery: MySQLCommand, @unchecked Sendable {
    enum State {
        case ready
        case columns(total: Int)
        case rows
        case done
    }

    let sql: String
    let maxRows: Int
    var state: State = .ready
    var columns: [MySQLProtocol.ColumnDefinition41] = []
    var rows: [[String?]] = []
    var truncated = false
    var affectedRows: UInt64?
    var lastInsertID: UInt64?
    var warnings: UInt16 = 0
    var info = ""

    init(sql: String, maxRows: Int) {
        self.sql = sql
        self.maxRows = maxRows
    }

    func activate(capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        MySQLCommandState(response: [try MySQLPacket.encode(MySQLProtocol.COM_QUERY(query: sql), capabilities: capabilities)])
    }

    func handle(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        if packet.isError {
            state = .done
            let err = try packet.decode(MySQLProtocol.ERR_Packet.self, capabilities: capabilities)
            throw DatabaseError("ERROR \(err.errorCode.rawValue)\(err.sqlState.map { " (\($0))" } ?? ""): \(err.errorMessage)")
        }
        switch state {
        case .ready:
            if packet.isOK {
                parseOK(&packet)
                state = .done
                return MySQLCommandState(done: true)
            }
            if packet.payload.getInteger(at: packet.payload.readerIndex, as: UInt8.self) == 0xFB {
                throw DatabaseError(L("LOAD DATA LOCAL INFILE is not supported"))
            }
            guard let count = Self.readLenenc(&packet.payload) else { throw DatabaseError(L("Malformed result set header")) }
            state = .columns(total: Int(count))
            return MySQLCommandState()
        case .columns(let total):
            columns.append(try packet.decode(MySQLProtocol.ColumnDefinition41.self, capabilities: capabilities))
            if columns.count == total { state = .rows }
            return MySQLCommandState()
        case .rows:
            if packet.isEOF && packet.payload.readableBytes < 0xFF_FFFF {
                state = .done
                return MySQLCommandState(done: true)
            }
            let row = try MySQLProtocol.TextResultSetRow.decode(from: &packet, columnCount: columns.count)
            if rows.count >= maxRows {
                truncated = true
            } else {
                var out: [String?] = []
                out.reserveCapacity(columns.count)
                for (i, value) in row.values.enumerated() {
                    out.append(value.map { Self.render($0, column: columns[i]) })
                }
                rows.append(out)
            }
            return MySQLCommandState()
        case .done:
            throw DatabaseError(L("Unexpected packet after query completed"))
        }
    }

    private func parseOK(_ packet: inout MySQLPacket) {
        _ = packet.payload.readInteger(as: UInt8.self)
        affectedRows = Self.readLenenc(&packet.payload)
        lastInsertID = Self.readLenenc(&packet.payload)
        _ = packet.payload.readInteger(endianness: .little, as: UInt16.self)
        warnings = packet.payload.readInteger(endianness: .little, as: UInt16.self) ?? 0
        if packet.payload.readableBytes > 0 {
            // With CLIENT_SESSION_TRACK the info string is length-encoded; otherwise it runs to the end of the packet.
            var copy = packet.payload
            if let len = Self.readLenenc(&copy), Int(len) <= copy.readableBytes, let s = copy.readString(length: Int(len)) {
                info = s
            } else {
                info = packet.payload.readString(length: packet.payload.readableBytes) ?? ""
            }
            info = info.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        }
    }

    static func readLenenc(_ buffer: inout ByteBuffer) -> UInt64? {
        guard let first = buffer.readInteger(as: UInt8.self) else { return nil }
        switch first {
        case 0xFC: return buffer.readInteger(endianness: .little, as: UInt16.self).map(UInt64.init)
        case 0xFD:
            guard let bytes = buffer.readBytes(length: 3) else { return nil }
            return UInt64(bytes[0]) | UInt64(bytes[1]) << 8 | UInt64(bytes[2]) << 16
        case 0xFE: return buffer.readInteger(endianness: .little, as: UInt64.self)
        default: return UInt64(first)
        }
    }

    static func render(_ buffer: ByteBuffer, column: MySQLProtocol.ColumnDefinition41) -> String {
        var buffer = buffer
        let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
        if column.columnType == .bit {
            var v: UInt64 = 0
            for b in bytes { v = v << 8 | UInt64(b) }
            return String(v)
        }
        if column.characterSet.rawValue == 63 && [.tinyBlob, .mediumBlob, .longBlob, .blob, .varString, .string, .geometry, .varchar].contains(column.columnType) {
            if let s = String(bytes: bytes, encoding: .utf8), !s.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" && $0 != "\t" && $0 != "\r" }) {
                return s
            }
            return "0x" + bytes.map { String(format: "%02X", $0) }.joined()
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    var resultColumns: [ResultColumn] {
        columns.map { ResultColumn(name: $0.name, typeName: Self.typeName($0)) }
    }

    static func typeName(_ c: MySQLProtocol.ColumnDefinition41) -> String {
        let binary = c.characterSet.rawValue == 63
        switch c.columnType {
        case .tiny: return "tinyint"
        case .short: return "smallint"
        case .int24: return "mediumint"
        case .long: return "int"
        case .longlong: return "bigint"
        case .float: return "float"
        case .double: return "double"
        case .decimal, .newdecimal: return "decimal"
        case .varchar, .varString: return binary ? "varbinary" : "varchar"
        case .string: return binary ? "binary" : "char"
        case .tinyBlob, .mediumBlob, .longBlob, .blob: return binary ? "blob" : "text"
        case .date, .newdate: return "date"
        case .time, .time2: return "time"
        case .datetime, .datetime2: return "datetime"
        case .timestamp, .timestamp2: return "timestamp"
        case .year: return "year"
        case .bit: return "bit"
        case .json: return "json"
        case .enum: return "enum"
        case .set: return "set"
        case .geometry: return "geometry"
        case .null: return "null"
        default: return c.columnType.name.replacingOccurrences(of: "MYSQL_TYPE_", with: "").lowercased()
        }
    }
}

public final class MySQLDriver: SQLDatabaseDriver, @unchecked Sendable {
    public let config: ConnectionConfig
    public let dialect: SQLDialect = .mysql

    private let lock = AsyncLock()
    private let stateLock = NSLock()
    private var connection: MySQLConnection?
    private var connectionID: String?
    private var isRunning = false
    private let logger: Logger = {
        var l = Logger(label: "wedb.mysql")
        l.logLevel = .critical
        return l
    }()

    public init(config: ConnectionConfig) {
        self.config = config
    }

    private func tlsConfiguration() -> TLSConfiguration? {
        switch config.sslMode {
        case .disable: return nil
        case .prefer, .require:
            var t = TLSConfiguration.makeClientConfiguration()
            t.certificateVerification = .none
            return t
        case .verifyFull: return .makeClientConfiguration()
        }
    }

    private func openConnection() async throws -> MySQLConnection {
        let eventLoop = MultiThreadedEventLoopGroup.singleton.next()
        let host = config.host, port = config.port
        let address = try await withTimeout(seconds: config.connectTimeout) {
            try SocketAddress.makeAddressResolvingHost(host, port: port)
        }
        let conn = try await withTimeout(seconds: config.connectTimeout) { [config, logger] in
            try await MySQLConnection.connect(
                to: address,
                username: config.username,
                database: config.database,
                password: config.password.isEmpty ? nil : config.password,
                tlsConfiguration: self.tlsConfiguration(),
                serverHostname: config.sslMode == .verifyFull ? host : nil,
                logger: logger,
                on: eventLoop
            ).get()
        }
        return conn
    }

    private func current() async throws -> MySQLConnection {
        if let c = stateLock.withLock({ connection }), !c.isClosed { return c }
        let c = try await openConnection()
        let id = try await raw(c, "SELECT CONNECTION_ID()").rows.first?.first ?? nil
        _ = try await raw(c, "SET NAMES utf8mb4")
        if config.readOnly {
            _ = try await raw(c, "SET SESSION TRANSACTION READ ONLY")
        }
        stateLock.withLock {
            connection = c
            connectionID = id
        }
        return c
    }

    public func connect() async throws {
        try await lock.withLock { _ = try await self.current() }
    }

    public func disconnect() async {
        let c = stateLock.withLock { () -> MySQLConnection? in
            let c = connection
            connection = nil
            return c
        }
        try? await c?.close().get()
    }

    private func raw(_ conn: MySQLConnection, _ sql: String, maxRows: Int = Int.max) async throws -> MySQLTextQuery {
        let command = MySQLTextQuery(sql: sql, maxRows: maxRows)
        try await conn.send(command, logger: logger).get()
        return command
    }

    private func rows(_ sql: String) async throws -> [[String?]] {
        try await lock.withLock {
            try await self.raw(try await self.current(), sql).rows
        }
    }

    private func lit(_ s: String) -> String { dialect.literal(s) }

    // MARK: Metadata

    public func serverVersion() async throws -> String {
        let r = try await rows("SELECT VERSION(), @@version_comment")
        return (r.first ?? []).compactMap { $0 }.joined(separator: " ")
    }

    public func databases() async throws -> [String] {
        try await rows("SHOW DATABASES").compactMap { $0.first ?? nil }
    }

    public func schemas(in database: String) async throws -> [String] { [] }

    public func objects(in database: String, schema: String?) async throws -> [DBObject] {
        let r = try await rows("""
            SELECT TABLE_NAME, TABLE_TYPE, TABLE_COMMENT, TABLE_ROWS FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = \(lit(database)) ORDER BY TABLE_NAME
            """)
        return r.map {
            DBObject(name: $0[0] ?? "", kind: $0[1] == "VIEW" ? .view : .table, schema: nil,
                     comment: ($0[2]?.isEmpty ?? true) ? nil : $0[2], rowEstimate: $0[3].flatMap { Int($0) })
        }
    }

    public func structure(of table: TableRef) async throws -> TableStructure {
        let db = lit(table.database), name = lit(table.name)
        let cols = try await rows("""
            SELECT COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, COLUMN_KEY, EXTRA, COLUMN_COMMENT
            FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = \(db) AND TABLE_NAME = \(name) ORDER BY ORDINAL_POSITION
            """).map {
            ColumnInfo(name: $0[0] ?? "", dataType: $0[1] ?? "", nullable: $0[2] == "YES", defaultValue: $0[3],
                       isPrimaryKey: $0[4] == "PRI", extra: $0[5] ?? "", comment: $0[6] ?? "")
        }
        let idx = try await rows("""
            SELECT INDEX_NAME, MIN(NON_UNIQUE), GROUP_CONCAT(COALESCE(COLUMN_NAME, EXPRESSION) ORDER BY SEQ_IN_INDEX SEPARATOR ','), MIN(INDEX_TYPE)
            FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = \(db) AND TABLE_NAME = \(name)
            GROUP BY INDEX_NAME ORDER BY INDEX_NAME = 'PRIMARY' DESC, INDEX_NAME
            """).map {
            IndexInfo(name: $0[0] ?? "", columns: ($0[2] ?? "").components(separatedBy: ","), isUnique: $0[1] == "0",
                      isPrimary: $0[0] == "PRIMARY", definition: $0[3] ?? "")
        }
        let fks = try await rows("""
            SELECT k.CONSTRAINT_NAME, GROUP_CONCAT(k.COLUMN_NAME ORDER BY k.ORDINAL_POSITION SEPARATOR ','),
                   MIN(k.REFERENCED_TABLE_NAME), GROUP_CONCAT(k.REFERENCED_COLUMN_NAME ORDER BY k.ORDINAL_POSITION SEPARATOR ','),
                   MIN(r.UPDATE_RULE), MIN(r.DELETE_RULE)
            FROM information_schema.KEY_COLUMN_USAGE k
            JOIN information_schema.REFERENTIAL_CONSTRAINTS r ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME
            WHERE k.TABLE_SCHEMA = \(db) AND k.TABLE_NAME = \(name) AND k.REFERENCED_TABLE_NAME IS NOT NULL
            GROUP BY k.CONSTRAINT_NAME ORDER BY k.CONSTRAINT_NAME
            """).map {
            ForeignKeyInfo(name: $0[0] ?? "", columns: ($0[1] ?? "").components(separatedBy: ","), referencedTable: $0[2] ?? "",
                           referencedColumns: ($0[3] ?? "").components(separatedBy: ","), onUpdate: $0[4] ?? "", onDelete: $0[5] ?? "")
        }
        let showSQL = table.kind == .view ? "SHOW CREATE VIEW" : "SHOW CREATE TABLE"
        var ddl = (try await rows("\(showSQL) \(dialect.qualifiedName(table))").first?[1] ?? nil) ?? ""
        if !ddl.isEmpty { ddl += ";" }
        return TableStructure(columns: cols, indexes: idx, foreignKeys: fks, ddl: ddl)
    }

    // MARK: Data

    public func fetch(_ table: TableRef, page: PageRequest) async throws -> QueryResult {
        let sql = dialect.selectPage(table, page: page)
        return try await lock.withLock {
            let conn = try await self.current()
            let (q, elapsed) = try await measure { try await self.raw(conn, sql) }
            return QueryResult(statement: sql, columns: q.resultColumns, rows: q.rows, duration: elapsed)
        }
    }

    public func count(_ table: TableRef, filter: String) async throws -> Int {
        let r = try await rows(dialect.countQuery(table, filter: filter))
        return r.first?.first.flatMap { $0 }.flatMap { Int($0) } ?? 0
    }

    public func execute(_ text: String, database: String?, schema: String?, maxRows: Int) async throws -> [QueryResult] {
        let statements = SQLSplitter.split(text, dialect: .mysql)
        guard !statements.isEmpty else { return [] }
        return try await lock.withLock {
            let conn = try await self.current()
            if let database, !database.isEmpty {
                _ = try await self.raw(conn, "USE \(self.dialect.quoteIdentifier(database))")
            }
            self.stateLock.withLock { self.isRunning = true }
            defer { self.stateLock.withLock { self.isRunning = false } }
            var results: [QueryResult] = []
            for statement in statements {
                do {
                    let (q, elapsed) = try await measure { try await self.raw(conn, statement, maxRows: maxRows) }
                    var message: String?
                    if q.columns.isEmpty {
                        var parts: [String] = []
                        if !q.info.isEmpty { parts.append(q.info) }
                        if let id = q.lastInsertID, id > 0 { parts.append(L("Last insert ID: {0}", id)) }
                        if q.warnings > 0 { parts.append(L("{0} warning(s)", q.warnings)) }
                        message = parts.isEmpty ? "OK" : parts.joined(separator: " · ")
                    }
                    results.append(QueryResult(
                        statement: statement, columns: q.resultColumns, rows: q.rows,
                        affectedRows: q.affectedRows.map { Int($0) }, message: message,
                        duration: elapsed, isTruncated: q.truncated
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
            let conn = try await self.current()
            _ = try await self.raw(conn, "START TRANSACTION")
            var total = 0
            do {
                for s in statements {
                    let q = try await self.raw(conn, s)
                    total += Int(q.affectedRows ?? 0)
                }
                _ = try await self.raw(conn, "COMMIT")
                return total
            } catch {
                _ = try? await self.raw(conn, "ROLLBACK")
                throw error
            }
        }
    }

    public func applyDDL(_ statements: [String], database: String?) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        guard !statements.isEmpty else { return }
        try await lock.withLock {
            let conn = try await self.current()
            if let database, !database.isEmpty {
                _ = try await self.raw(conn, "USE \(self.dialect.quoteIdentifier(database))")
            }
            for s in statements {
                _ = try await self.raw(conn, s)
            }
        }
    }

    public func cancelRunningQuery() async {
        let id: String? = stateLock.withLock { isRunning ? connectionID : nil }
        guard let id, let side = try? await openConnection() else { return }
        _ = try? await raw(side, "KILL QUERY \(id)")
        try? await side.close().get()
    }

    // MARK: DDL

    public func truncate(_ table: TableRef) async throws {
        _ = try await rows("TRUNCATE TABLE \(dialect.qualifiedName(table))")
    }

    public func drop(_ table: TableRef) async throws {
        _ = try await rows("DROP \(table.kind == .view ? "VIEW" : "TABLE") \(dialect.qualifiedName(table))")
    }

    public func createDatabase(_ name: String) async throws {
        _ = try await rows("CREATE DATABASE \(dialect.quoteIdentifier(name)) CHARACTER SET utf8mb4")
    }

    public func dropDatabase(_ name: String) async throws {
        _ = try await rows("DROP DATABASE \(dialect.quoteIdentifier(name))")
    }

    public func processList() async throws -> QueryResult {
        let sql = "SHOW FULL PROCESSLIST"
        return try await lock.withLock {
            let conn = try await self.current()
            let (q, elapsed) = try await measure { try await self.raw(conn, sql) }
            return QueryResult(statement: sql, columns: q.resultColumns, rows: q.rows, duration: elapsed)
        }
    }

    public func killProcess(_ id: String) async throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
        _ = try await rows("KILL \(Int(id) ?? -1)")
    }
}

struct TimeoutError: LocalizedError {
    var seconds: Int
    var errorDescription: String? { L("Connection timed out after {0}s", seconds) }
}

func withTimeout<T: Sendable>(seconds: Int, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(1, seconds)) * 1_000_000_000)
            throw TimeoutError(seconds: seconds)
        }
        let value = try await group.next()!
        group.cancelAll()
        return value
    }
}
