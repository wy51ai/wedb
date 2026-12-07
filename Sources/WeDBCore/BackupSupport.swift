import BSON
import Foundation
import zlib

// MARK: - Types

public enum BackupFormat: String, CaseIterable, Identifiable, Sendable {
    case sql
    case sqliteBinary
    case mongoNDJSON
    case mongoScript
    case redisScript
    case esNDJSON

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sql: return L("SQL Script (.sql)")
        case .sqliteBinary: return L("SQLite Binary Copy (.sqlite)")
        case .mongoNDJSON: return L("Extended JSON Lines (.jsonl)")
        case .mongoScript: return L("MongoDB Shell Script (.js)")
        case .redisScript: return L("Redis Commands (.redis)")
        case .esNDJSON: return L("Elasticsearch NDJSON (.ndjson)")
        }
    }

    public var fileExtension: String {
        switch self {
        case .sql: return "sql"
        case .sqliteBinary: return "sqlite"
        case .mongoNDJSON: return "jsonl"
        case .mongoScript: return "js"
        case .redisScript: return "redis"
        case .esNDJSON: return "ndjson"
        }
    }

    public var supportsCompression: Bool {
        self != .sqliteBinary
    }

    public var supportsObjectSelection: Bool {
        self != .sqliteBinary
    }

    public var supportsStructureDataOptions: Bool {
        switch self {
        case .sql, .mongoNDJSON, .mongoScript, .esNDJSON: return true
        case .sqliteBinary, .redisScript: return false
        }
    }

    public var supportsTransactionOption: Bool {
        self == .sql
    }

    public static func supported(for kind: DatabaseKind) -> [BackupFormat] {
        switch kind {
        case .postgres, .mysql, .mariadb, .clickhouse: return [.sql]
        case .sqlite: return [.sqliteBinary, .sql]
        case .mongodb: return [.mongoNDJSON, .mongoScript]
        case .redis: return [.redisScript]
        case .elasticsearch: return [.esNDJSON]
        }
    }

    public static func defaultFormat(for kind: DatabaseKind) -> BackupFormat {
        supported(for: kind).first ?? .sql
    }
}

public struct BackupOptions: Sendable {
    public var database: String
    /// PostgreSQL only: `nil` means all user schemas in `database`.
    public var schema: String?
    /// `nil` backs up all user objects in the target scope; non-nil restricts to those objects.
    public var objects: [DBObject]?
    public var format: BackupFormat
    public var compress: Bool
    public var includeStructure: Bool
    public var includeData: Bool
    public var includeDrop: Bool
    public var wrapInTransaction: Bool
    public var batchSize: Int

    public init(
        database: String,
        schema: String? = nil,
        objects: [DBObject]? = nil,
        format: BackupFormat,
        compress: Bool = false,
        includeStructure: Bool = true,
        includeData: Bool = true,
        includeDrop: Bool = false,
        wrapInTransaction: Bool = true,
        batchSize: Int = 200
    ) {
        self.database = database
        self.schema = schema
        self.objects = objects
        self.format = format
        self.compress = format.supportsCompression ? compress : false
        self.includeStructure = includeStructure
        self.includeData = includeData
        self.includeDrop = includeDrop
        self.wrapInTransaction = wrapInTransaction
        self.batchSize = max(1, min(batchSize, 2000))
    }

    public func suggestedFilename(connectionName: String) -> String {
        let baseRaw = !database.isEmpty ? database : connectionName
        let base = Self.sanitizeFilename(schema.map { "\(baseRaw)_\($0)" } ?? baseRaw)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = df.string(from: Date())
        let ext = format.fileExtension + (compress && format.supportsCompression ? ".gz" : "")
        return "\(base)_\(stamp).\(ext)"
    }

    private static func sanitizeFilename(_ s: String) -> String {
        let cleaned = s.map { c -> Character in
            (c.isLetter || c.isNumber || c == "-" || c == "_") ? c : "_"
        }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return result.isEmpty ? "backup" : result
    }
}

public struct BackupProgress: Sendable {
    public var phase: String
    public var currentObject: String
    public var completedObjects: Int
    public var totalObjects: Int
    public var recordsProcessed: Int
    public var bytesWritten: Int64
    public var fraction: Double?

    public init(
        phase: String,
        currentObject: String = "",
        completedObjects: Int = 0,
        totalObjects: Int = 0,
        recordsProcessed: Int = 0,
        bytesWritten: Int64 = 0,
        fraction: Double? = nil
    ) {
        self.phase = phase
        self.currentObject = currentObject
        self.completedObjects = completedObjects
        self.totalObjects = totalObjects
        self.recordsProcessed = recordsProcessed
        self.bytesWritten = bytesWritten
        self.fraction = fraction
    }
}

public struct BackupSummary: Sendable {
    public var fileURL: URL
    public var format: BackupFormat
    public var compressed: Bool
    public var objectsCount: Int
    public var recordsCount: Int
    public var bytesWritten: Int64
    public var duration: TimeInterval
    public var warnings: [String]

    public init(
        fileURL: URL,
        format: BackupFormat,
        compressed: Bool,
        objectsCount: Int,
        recordsCount: Int,
        bytesWritten: Int64,
        duration: TimeInterval,
        warnings: [String] = []
    ) {
        self.fileURL = fileURL
        self.format = format
        self.compressed = compressed
        self.objectsCount = objectsCount
        self.recordsCount = recordsCount
        self.bytesWritten = bytesWritten
        self.duration = duration
        self.warnings = warnings
    }
}

public struct RestoreOptions: Sendable {
    public var database: String
    public var schema: String?
    public var stopOnError: Bool
    public var dropExisting: Bool

    public init(database: String, schema: String? = nil, stopOnError: Bool = true, dropExisting: Bool = false) {
        self.database = database
        self.schema = schema
        self.stopOnError = stopOnError
        self.dropExisting = dropExisting
    }
}

public struct RestoreSummary: Sendable {
    public var fileURL: URL
    public var statementsExecuted: Int
    public var objectsRestored: Int
    public var recordsRestored: Int
    public var duration: TimeInterval
    public var errors: [String]

    public init(
        fileURL: URL,
        statementsExecuted: Int,
        objectsRestored: Int,
        recordsRestored: Int,
        duration: TimeInterval,
        errors: [String] = []
    ) {
        self.fileURL = fileURL
        self.statementsExecuted = statementsExecuted
        self.objectsRestored = objectsRestored
        self.recordsRestored = recordsRestored
        self.duration = duration
        self.errors = errors
    }
}

public enum DetectedBackupFile: Sendable {
    case sqliteBinary
    case sql(compressed: Bool)
    case mongoNDJSON(compressed: Bool)
    case mongoScript(compressed: Bool)
    case redisScript(compressed: Bool)
    case esNDJSON(compressed: Bool)

    public var displayName: String {
        switch self {
        case .sqliteBinary:
            return L("SQLite Binary Database")
        case .sql(let gz):
            return gz ? L("SQL Script (Gzip)") : L("SQL Script")
        case .mongoNDJSON(let gz):
            return gz ? L("MongoDB Extended JSON (Gzip)") : L("MongoDB Extended JSON")
        case .mongoScript(let gz):
            return gz ? L("MongoDB Shell Script (Gzip)") : L("MongoDB Shell Script")
        case .redisScript(let gz):
            return gz ? L("Redis Commands (Gzip)") : L("Redis Commands")
        case .esNDJSON(let gz):
            return gz ? L("Elasticsearch NDJSON (Gzip)") : L("Elasticsearch NDJSON")
        }
    }
}

// MARK: - Streaming File I/O (Plain + Gzip)

final class BackupWriter {
    let destinationURL: URL
    let tempURL: URL
    let compressed: Bool
    private var fileHandle: FileHandle?
    private var gzHandle: gzFile?
    private(set) var bytesWritten: Int64 = 0
    private var closed = false

    init(destinationURL: URL, compressed: Bool) throws {
        self.destinationURL = destinationURL
        self.compressed = compressed
        let dir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempURL = dir.appendingPathComponent(".\(destinationURL.lastPathComponent).wedb-tmp-\(UUID().uuidString)")
        if compressed {
            guard let gz = gzopen(tempURL.path, "wb6") else {
                throw DatabaseError(L("Could not open backup file for writing: {0}", destinationURL.lastPathComponent))
            }
            self.gzHandle = gz
        } else {
            guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
                throw DatabaseError(L("Could not create backup file: {0}", destinationURL.lastPathComponent))
            }
            self.fileHandle = try FileHandle(forWritingTo: tempURL)
        }
    }

    deinit {
        if !closed { abort() }
    }

    func write(_ text: String) throws {
        guard !text.isEmpty else { return }
        try write(Data(text.utf8))
    }

    func writeLine(_ text: String = "") throws {
        try write(text + "\n")
    }

    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        if compressed {
            guard let gz = gzHandle else { throw DatabaseError(L("Backup stream is closed")) }
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var remaining = data.count
                var offset = 0
                while remaining > 0 {
                    let chunk = min(remaining, 1 << 20)
                    let written = gzwrite(gz, base.advanced(by: offset), UInt32(chunk))
                    if written <= 0 {
                        var errnum: Int32 = 0
                        let msg = gzerror(gz, &errnum).map { String(cString: $0) } ?? "zlib write error"
                        throw DatabaseError(msg)
                    }
                    offset += Int(written)
                    remaining -= Int(written)
                }
            }
            bytesWritten += Int64(data.count)
        } else {
            guard let fh = fileHandle else { throw DatabaseError(L("Backup stream is closed")) }
            try fh.write(contentsOf: data)
            bytesWritten += Int64(data.count)
        }
    }

    /// Flushes, closes, and atomically moves the temporary file into place. Returns final disk file size.
    func finish() throws -> Int64 {
        guard !closed else { return diskSize(of: destinationURL) }
        closed = true
        if compressed, let gz = gzHandle {
            gzHandle = nil
            let rc = gzclose(gz)
            if rc != Z_OK {
                try? FileManager.default.removeItem(at: tempURL)
                throw DatabaseError(L("Failed to finalize compressed backup (zlib code {0})", rc))
            }
        }
        if let fh = fileHandle {
            fileHandle = nil
            try fh.close()
        }
        try Self.moveAtomically(from: tempURL, to: destinationURL)
        return diskSize(of: destinationURL)
    }

    func abort() {
        guard !closed else { return }
        closed = true
        if let gz = gzHandle {
            gzHandle = nil
            _ = gzclose(gz)
        }
        if let fh = fileHandle {
            fileHandle = nil
            try? fh.close()
        }
        try? FileManager.default.removeItem(at: tempURL)
    }

    static func moveAtomically(from tempURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destinationURL)
        }
    }

    private func diskSize(of url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? bytesWritten
    }
}

enum BackupReader {
    static func isGzipFile(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let header = (try? fh.read(upToCount: 2)) ?? Data()
        return header.count == 2 && header[0] == 0x1F && header[1] == 0x8B
    }

    static func readAllText(from url: URL) throws -> String {
        if isGzipFile(url) {
            guard let gz = gzopen(url.path, "rb") else {
                throw DatabaseError(L("Could not open compressed backup file"))
            }
            defer { _ = gzclose(gz) }
            var out = Data()
            var buf = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = gzread(gz, &buf, UInt32(buf.count))
                if n > 0 {
                    out.append(buf, count: Int(n))
                } else if n == 0 {
                    break
                } else {
                    var errnum: Int32 = 0
                    let msg = gzerror(gz, &errnum).map { String(cString: $0) } ?? "zlib read error"
                    throw DatabaseError(msg)
                }
            }
            guard let text = String(data: out, encoding: .utf8) else {
                throw DatabaseError(L("Backup file is not valid UTF-8 text"))
            }
            return text
        }
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw DatabaseError(L("Backup file is not valid UTF-8 text"))
        }
        return text
    }

    /// Streams lines from either a plain text file or a `.gz` gzip file with bounded memory usage.
    static func forEachLine(in url: URL, _ body: (String) async throws -> Void) async throws {
        let isGz = isGzipFile(url)
        var gz: gzFile?
        var fh: FileHandle?
        if isGz {
            guard let h = gzopen(url.path, "rb") else {
                throw DatabaseError(L("Could not open compressed backup file"))
            }
            gz = h
        } else {
            fh = try FileHandle(forReadingFrom: url)
        }
        defer {
            if let gz { _ = gzclose(gz) }
            if let fh { try? fh.close() }
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        let newline: UInt8 = 0x0A
        let cr: UInt8 = 0x0D

        func emitLine(_ slice: Data) async throws {
            var lineData = slice
            if lineData.last == cr { lineData.removeLast() }
            let line = String(decoding: lineData, as: UTF8.self)
            try await body(line)
        }

        while true {
            try Task.checkCancellation()
            let readData: Data
            if let gz {
                let n = gzread(gz, &chunk, UInt32(chunk.count))
                if n < 0 {
                    var errnum: Int32 = 0
                    let msg = gzerror(gz, &errnum).map { String(cString: $0) } ?? "zlib read error"
                    throw DatabaseError(msg)
                }
                if n == 0 { break }
                readData = Data(chunk[0..<Int(n)])
            } else if let fh {
                guard let d = try fh.read(upToCount: 65_536), !d.isEmpty else { break }
                readData = d
            } else {
                break
            }

            buffer.append(readData)
            var searchStart = buffer.startIndex
            while let nlIndex = buffer[searchStart...].firstIndex(of: newline) {
                let slice = buffer[searchStart..<nlIndex]
                try await emitLine(Data(slice))
                searchStart = buffer.index(after: nlIndex)
            }
            if searchStart > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<searchStart)
            }
        }

        if !buffer.isEmpty {
            try await emitLine(buffer)
        }
    }
}

// MARK: - SQL Formatting & Ordering Helpers

public enum SQLBackupFormatter {
    private static let finiteNumberPattern = try! NSRegularExpression(pattern: #"^-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?$"#)
    private static let hexLiteralPattern = try! NSRegularExpression(pattern: #"^0[xX][0-9a-fA-F]+$"#)

    private static let sqlNumericTypes: Set<String> = [
        "int", "int2", "int4", "int8", "integer", "smallint", "mediumint", "bigint", "tinyint",
        "numeric", "decimal", "real", "float", "float4", "float8", "double", "double precision",
        "oid", "year",
        "int16", "int32", "int64", "int128", "int256",
        "uint8", "uint16", "uint32", "uint64", "uint128", "uint256",
        "float32", "float64",
    ]

    public static func isFiniteNumber(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return finiteNumberPattern.firstMatch(in: text, range: range) != nil
    }

    public static func unwrapType(_ typeName: String) -> String {
        var t = typeName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while true {
            if t.hasPrefix("nullable("), t.hasSuffix(")") {
                t = String(t.dropFirst("nullable(".count).dropLast())
            } else if t.hasPrefix("lowcardinality("), t.hasSuffix(")") {
                t = String(t.dropFirst("lowcardinality(".count).dropLast())
            } else {
                break
            }
        }
        if let paren = t.firstIndex(of: "(") {
            t = String(t[..<paren]).trimmingCharacters(in: .whitespaces)
        }
        if let space = t.firstIndex(of: " "), t != "double precision" {
            t = String(t[..<space])
        }
        return t
    }

    public static func sqlLiteral(_ value: String?, columnType: String, dialect: SQLDialect) -> String {
        guard let value else { return "NULL" }
        let baseType = unwrapType(columnType)

        switch dialect {
        case .postgres:
            if baseType == "bool" || baseType == "boolean" {
                let lower = value.lowercased()
                if lower == "true" || lower == "t" { return "TRUE" }
                if lower == "false" || lower == "f" { return "FALSE" }
            }
            if sqlNumericTypes.contains(baseType), isFiniteNumber(value) {
                return value
            }
            return dialect.literal(value)

        case .mysql:
            if ["blob", "tinyblob", "mediumblob", "longblob", "binary", "varbinary", "geometry"].contains(baseType) {
                let range = NSRange(value.startIndex..., in: value)
                if hexLiteralPattern.firstMatch(in: value, range: range) != nil {
                    return value
                }
            }
            if baseType == "bit", value.allSatisfy(\.isASCII), value.allSatisfy(\.isNumber), !value.isEmpty {
                return value
            }
            if sqlNumericTypes.contains(baseType), isFiniteNumber(value) {
                return value
            }
            return dialect.literal(value)

        case .sqlite:
            if sqlNumericTypes.contains(baseType), isFiniteNumber(value) {
                return value
            }
            return dialect.literal(value)

        case .clickhouse:
            if baseType == "bool" {
                let lower = value.lowercased()
                if lower == "true" || lower == "false" { return lower }
            }
            if sqlNumericTypes.contains(baseType), isFiniteNumber(value) {
                return value
            }
            return dialect.literal(value)
        }
    }

    public static func isComputedGenerated(_ col: ColumnInfo) -> Bool {
        let extra = col.extra.uppercased()
        return extra.contains("GENERATED") && !extra.contains("IDENTITY")
    }

    public static func isAlwaysIdentity(_ col: ColumnInfo) -> Bool {
        col.extra.uppercased().contains("GENERATED ALWAYS AS IDENTITY")
    }

    public static func multiRowInsert(
        tableName: String,
        columns: [ResultColumn],
        rows: [[String?]],
        dialect: SQLDialect,
        overridingSystemValue: Bool = false
    ) -> String {
        guard !columns.isEmpty, !rows.isEmpty else { return "" }
        let colList = columns.map { dialect.quoteIdentifier($0.name) }.joined(separator: ", ")
        let overrideClause = (dialect == .postgres && overridingSystemValue) ? " OVERRIDING SYSTEM VALUE" : ""
        let tuples = rows.map { row -> String in
            let vals = columns.enumerated().map { idx, col -> String in
                let cell = idx < row.count ? row[idx] : nil
                return sqlLiteral(cell, columnType: col.typeName, dialect: dialect)
            }.joined(separator: ", ")
            return "  (\(vals))"
        }
        return "INSERT INTO \(tableName) (\(colList))\(overrideClause) VALUES\n" + tuples.joined(separator: ",\n") + ";\n"
    }

    public static func multiRowInsertFromLiterals(
        tableName: String,
        columnNames: [String],
        literalRows: [[String]],
        dialect: SQLDialect
    ) -> String {
        guard !columnNames.isEmpty, !literalRows.isEmpty else { return "" }
        let colList = columnNames.map { dialect.quoteIdentifier($0) }.joined(separator: ", ")
        let tuples = literalRows.map { "  (\($0.joined(separator: ", ")))" }
        return "INSERT INTO \(tableName) (\(colList)) VALUES\n" + tuples.joined(separator: ",\n") + ";\n"
    }

    /// Sorts tables topologically so foreign-key referenced (parent) tables come before referencing (child) tables.
    public static func topologicalSortTables(_ tables: [TableRef], structures: [TableRef: TableStructure]) -> [TableRef] {
        guard tables.count > 1 else { return tables }

        func normalizeRef(_ raw: String, defaultSchema: String?) -> String {
            let unquoted = raw.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "`", with: "").trimmingCharacters(in: .whitespaces)
            if unquoted.contains(".") { return unquoted.lowercased() }
            if let s = defaultSchema, !s.isEmpty { return "\(s).\(unquoted)".lowercased() }
            return unquoted.lowercased()
        }

        func key(for t: TableRef) -> String {
            if let s = t.schema, !s.isEmpty { return "\(s).\(t.name)".lowercased() }
            return t.name.lowercased()
        }

        var indexByKey: [String: Int] = [:]
        var indexByBareName: [String: Int] = [:]
        for (i, t) in tables.enumerated() {
            indexByKey[key(for: t)] = i
            if indexByBareName[t.name.lowercased()] == nil {
                indexByBareName[t.name.lowercased()] = i
            }
        }

        var dependents: [[Int]] = Array(repeating: [], count: tables.count)
        var inDegree: [Int] = Array(repeating: 0, count: tables.count)
        var seenEdges = Set<Int>()

        for (childIdx, table) in tables.enumerated() {
            guard let structure = structures[table] else { continue }
            for fk in structure.foreignKeys {
                let norm = normalizeRef(fk.referencedTable, defaultSchema: table.schema)
                let parentIdx = indexByKey[norm] ?? indexByBareName[norm.split(separator: ".").last.map(String.init) ?? norm]
                guard let parentIdx, parentIdx != childIdx else { continue }
                let edgeKey = parentIdx * tables.count + childIdx
                if seenEdges.insert(edgeKey).inserted {
                    dependents[parentIdx].append(childIdx)
                    inDegree[childIdx] += 1
                }
            }
        }

        var ready: [Int] = (0..<tables.count).filter { inDegree[$0] == 0 }
        var ordered: [TableRef] = []
        ordered.reserveCapacity(tables.count)
        var visited = Set<Int>()

        while !ready.isEmpty {
            let current = ready.removeFirst()
            visited.insert(current)
            ordered.append(tables[current])
            for next in dependents[current] {
                inDegree[next] -= 1
                if inDegree[next] == 0 {
                    let insertPos = ready.firstIndex(where: { $0 > next }) ?? ready.endIndex
                    ready.insert(next, at: insertPos)
                }
            }
        }

        // Append any tables participating in FK cycles in their original order.
        for (i, t) in tables.enumerated() where !visited.contains(i) {
            ordered.append(t)
        }
        return ordered
    }
}

// MARK: - Backup & Restore Service

public enum BackupService {
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func detectBackupFile(url: URL, kind: DatabaseKind) -> DetectedBackupFile {
        if kind == .sqlite, SQLiteDriver.isSQLiteFile(url) {
            return .sqliteBinary
        }
        let gz = BackupReader.isGzipFile(url)
        let lower = url.lastPathComponent.lowercased()
        let baseName = lower.hasSuffix(".gz") ? String(lower.dropLast(3)) : lower

        switch kind {
        case .mongodb:
            if baseName.hasSuffix(".js") { return .mongoScript(compressed: gz) }
            return .mongoNDJSON(compressed: gz)
        case .redis:
            return .redisScript(compressed: gz)
        case .elasticsearch:
            return .esNDJSON(compressed: gz)
        default:
            return .sql(compressed: gz)
        }
    }

    public static func allowedRestoreExtensions(for kind: DatabaseKind) -> [String] {
        switch kind {
        case .sqlite: return ["sqlite", "db", "sqlite3", "sql", "gz"]
        case .postgres, .mysql, .mariadb, .clickhouse: return ["sql", "gz"]
        case .mongodb: return ["jsonl", "ndjson", "json", "js", "gz"]
        case .redis: return ["redis", "txt", "gz"]
        case .elasticsearch: return ["ndjson", "jsonl", "json", "gz"]
        }
    }

    /// Loads user-selectable objects for the backup picker UI.
    public static func listBackupObjects(driver: DatabaseDriver, database: String, schema: String?) async throws -> [DBObject] {
        let kind = driver.config.kind
        switch kind {
        case .postgres:
            if let schema, !schema.isEmpty {
                return try await driver.objects(in: database, schema: schema)
            }
            let schemas = try await driver.schemas(in: database).filter {
                $0 != "pg_catalog" && $0 != "information_schema"
            }
            var all: [DBObject] = []
            for s in schemas {
                let objs = try await driver.objects(in: database, schema: s)
                all.append(contentsOf: objs)
            }
            return all
        case .mongodb:
            return try await driver.objects(in: database, schema: nil).filter { $0.kind != .systemCollection }
        case .elasticsearch:
            return try await driver.objects(in: database, schema: nil).filter { $0.kind != .systemCollection }
        case .redis:
            if let redis = driver as? RedisDriver {
                let keys = try await redis.scanAllKeys(in: database)
                return keys.map { DBObject(name: $0, kind: .key) }
            }
            return try await driver.objects(in: database, schema: nil)
        default:
            return try await driver.objects(in: database, schema: schema)
        }
    }

    // MARK: - Backup Entry Point

    public static func backup(
        driver: DatabaseDriver,
        options: BackupOptions,
        to destinationURL: URL,
        onProgress: (@Sendable (BackupProgress) -> Void)? = nil
    ) async throws -> BackupSummary {
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> TimeInterval {
            Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        }

        switch options.format {
        case .sqliteBinary:
            guard let sqlite = driver as? SQLiteDriver else {
                throw DatabaseError(L("SQLite binary backup is only available for SQLite connections"))
            }
            return try await backupSQLiteBinary(sqlite: sqlite, options: options, to: destinationURL, elapsed: elapsed, onProgress: onProgress)

        case .sql:
            guard let sqlDriver = driver as? SQLDatabaseDriver else {
                throw DatabaseError(L("SQL backup is only supported for SQL databases"))
            }
            return try await backupSQL(driver: sqlDriver, options: options, to: destinationURL, elapsed: elapsed, onProgress: onProgress)

        case .mongoNDJSON:
            guard let mongo = driver as? MongoDriver else {
                throw DatabaseError(L("MongoDB backup is only available for MongoDB connections"))
            }
            return try await backupMongo(driver: mongo, options: options, shellScript: false, to: destinationURL, elapsed: elapsed, onProgress: onProgress)

        case .mongoScript:
            guard let mongo = driver as? MongoDriver else {
                throw DatabaseError(L("MongoDB backup is only available for MongoDB connections"))
            }
            return try await backupMongo(driver: mongo, options: options, shellScript: true, to: destinationURL, elapsed: elapsed, onProgress: onProgress)

        case .redisScript:
            guard let redis = driver as? RedisDriver else {
                throw DatabaseError(L("Redis backup is only available for Redis connections"))
            }
            return try await backupRedis(driver: redis, options: options, to: destinationURL, elapsed: elapsed, onProgress: onProgress)

        case .esNDJSON:
            guard let es = driver as? ElasticsearchDriver else {
                throw DatabaseError(L("Elasticsearch backup is only available for Elasticsearch connections"))
            }
            return try await backupElasticsearch(driver: es, options: options, to: destinationURL, elapsed: elapsed, onProgress: onProgress)
        }
    }

    // MARK: - SQLite Binary Backup

    private static func backupSQLiteBinary(
        sqlite: SQLiteDriver,
        options: BackupOptions,
        to destinationURL: URL,
        elapsed: () -> TimeInterval,
        onProgress: (@Sendable (BackupProgress) -> Void)?
    ) async throws -> BackupSummary {
        let dir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempURL = dir.appendingPathComponent(".\(destinationURL.lastPathComponent).wedb-tmp-\(UUID().uuidString)")
        let objectsCount = (try? await sqlite.objects(in: options.database.isEmpty ? "main" : options.database, schema: nil).count) ?? 0
        let cancelFlag = CancelFlag()

        do {
            try await withTaskCancellationHandler {
                try await sqlite.binaryBackup(
                    to: tempURL,
                    database: options.database.isEmpty ? "main" : options.database,
                    isCancelled: { cancelFlag.isCancelled },
                    onProgress: { done, total in
                        let frac = total > 0 ? min(1.0, Double(done) / Double(total)) : nil
                        onProgress?(BackupProgress(
                            phase: L("Copying SQLite pages…"),
                            currentObject: options.database.isEmpty ? "main" : options.database,
                            completedObjects: done,
                            totalObjects: total,
                            recordsProcessed: done,
                            bytesWritten: 0,
                            fraction: frac
                        ))
                    }
                )
            } onCancel: {
                cancelFlag.cancel()
            }
            try BackupWriter.moveAtomically(from: tempURL, to: destinationURL)
            let size = ((try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
            return BackupSummary(
                fileURL: destinationURL,
                format: .sqliteBinary,
                compressed: false,
                objectsCount: objectsCount,
                recordsCount: 0,
                bytesWritten: size,
                duration: elapsed()
            )
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    // MARK: - SQL Backup (PostgreSQL, MySQL, MariaDB, SQLite, ClickHouse)

    private static func backupSQL(
        driver: SQLDatabaseDriver,
        options: BackupOptions,
        to destinationURL: URL,
        elapsed: () -> TimeInterval,
        onProgress: (@Sendable (BackupProgress) -> Void)?
    ) async throws -> BackupSummary {
        guard options.includeStructure || options.includeData else {
            throw DatabaseError(L("Select at least Structure or Data to back up"))
        }

        let dialect = driver.dialect
        let kind = driver.config.kind
        let writer = try BackupWriter(destinationURL: destinationURL, compressed: options.compress)
        var warnings: [String] = []
        var totalRecords = 0

        do {
            onProgress?(BackupProgress(phase: L("Inspecting schema…"), fraction: nil))
            try Task.checkCancellation()

            let selectedObjects: [DBObject]
            if let explicit = options.objects {
                selectedObjects = explicit
            } else {
                selectedObjects = try await listBackupObjects(driver: driver, database: options.database, schema: options.schema)
            }

            let tableRefs = selectedObjects.filter { !$0.kind.isView }.map {
                TableRef(database: options.database, schema: $0.schema ?? options.schema, name: $0.name, kind: $0.kind)
            }
            let viewRefs = selectedObjects.filter { $0.kind.isView }.map {
                TableRef(database: options.database, schema: $0.schema ?? options.schema, name: $0.name, kind: $0.kind)
            }

            // Collect structures up front so we can topologically sort tables by foreign keys and inspect generated/identity columns.
            var structures: [TableRef: TableStructure] = [:]
            let totalToInspect = tableRefs.count + (options.includeStructure ? viewRefs.count : 0)
            for (idx, ref) in tableRefs.enumerated() {
                try Task.checkCancellation()
                onProgress?(BackupProgress(
                    phase: L("Reading table metadata…"),
                    currentObject: ref.displayName,
                    completedObjects: idx,
                    totalObjects: max(1, totalToInspect),
                    bytesWritten: writer.bytesWritten,
                    fraction: totalToInspect > 0 ? Double(idx) / Double(totalToInspect) * 0.15 : nil
                ))
                structures[ref] = try await driver.structure(of: ref)
            }

            let orderedTables = SQLBackupFormatter.topologicalSortTables(tableRefs, structures: structures)
            let serverVer = (try? await driver.serverVersion()) ?? kind.displayName

            // Header
            try writer.writeLine("-- WeDB SQL Backup")
            try writer.writeLine("-- Engine: \(kind.displayName) (\(serverVer))")
            try writer.writeLine("-- Database: \(options.database)" + (options.schema.map { " (schema: \($0))" } ?? ""))
            try writer.writeLine("-- Generated: \(isoFormatter.string(from: Date()))")
            try writer.writeLine()

            switch dialect {
            case .postgres:
                try writer.writeLine("SET standard_conforming_strings = on;")
                try writer.writeLine("SET check_function_bodies = false;")
                if options.wrapInTransaction { try writer.writeLine("BEGIN;") }
                try writer.writeLine()
                if options.includeStructure {
                    let schemasNeeded = Set(
                        (orderedTables + viewRefs).compactMap(\.schema).filter { !$0.isEmpty && $0 != "public" }
                    ).sorted()
                    for s in schemasNeeded {
                        try writer.writeLine("CREATE SCHEMA IF NOT EXISTS \(dialect.quoteIdentifier(s));")
                    }
                    if !schemasNeeded.isEmpty { try writer.writeLine() }
                }

            case .mysql:
                try writer.writeLine("SET NAMES utf8mb4;")
                try writer.writeLine("SET FOREIGN_KEY_CHECKS = 0;")
                try writer.writeLine("SET SQL_MODE = 'NO_AUTO_VALUE_ON_ZERO';")
                if options.wrapInTransaction { try writer.writeLine("START TRANSACTION;") }
                try writer.writeLine()

            case .sqlite:
                try writer.writeLine("PRAGMA foreign_keys = OFF;")
                if options.wrapInTransaction { try writer.writeLine("BEGIN TRANSACTION;") }
                try writer.writeLine()

            case .clickhouse:
                break
            }

            // Drop views first (reverse dependency safety) if requested with structure
            if options.includeDrop && options.includeStructure && !viewRefs.isEmpty {
                for v in viewRefs.reversed() {
                    let qn = sqlObjectName(v, dialect: dialect)
                    let kw = v.kind == .materializedView ? "MATERIALIZED VIEW" : "VIEW"
                    let cascade = dialect == .postgres ? " CASCADE" : ""
                    try writer.writeLine("DROP \(kw) IF EXISTS \(qn)\(cascade);")
                }
                try writer.writeLine()
            }

            let totalWorkUnits = max(1, orderedTables.count + (options.includeStructure ? viewRefs.count : 0))
            var completedUnits = 0

            // Tables: DDL + Data
            for ref in orderedTables {
                try Task.checkCancellation()
                guard let structure = structures[ref] else { continue }
                let sqlName = sqlObjectName(ref, dialect: dialect)

                try writer.writeLine("-- --------------------------------------------------")
                try writer.writeLine("-- Table: \(ref.displayName)")
                try writer.writeLine("-- --------------------------------------------------")

                if options.includeDrop {
                    if options.includeStructure {
                        let cascade = dialect == .postgres ? " CASCADE" : ""
                        try writer.writeLine("DROP TABLE IF EXISTS \(sqlName)\(cascade);")
                    } else if options.includeData {
                        if dialect == .sqlite {
                            try writer.writeLine("DELETE FROM \(sqlName);")
                        } else {
                            try writer.writeLine("TRUNCATE TABLE \(sqlName);")
                        }
                    }
                }

                if options.includeStructure, !structure.ddl.isEmpty {
                    let ddl = structure.ddl.trimmingCharacters(in: .whitespacesAndNewlines)
                    try writer.writeLine(ddl.hasSuffix(";") ? ddl : ddl + ";")
                    try writer.writeLine()
                }

                if options.includeData {
                    let insertableCols = structure.columns.filter { !SQLBackupFormatter.isComputedGenerated($0) }
                    let colNames = insertableCols.map(\.name)
                    let hasAlwaysIdentity = dialect == .postgres && insertableCols.contains(where: SQLBackupFormatter.isAlwaysIdentity)
                    let sortKeys = structure.primaryKey.map { SortKey(column: $0, ascending: true) }
                    let pageSize = max(options.batchSize, 500)
                    var offset = 0

                    while true {
                        try Task.checkCancellation()
                        onProgress?(BackupProgress(
                            phase: L("Exporting table data…"),
                            currentObject: ref.displayName,
                            completedObjects: completedUnits,
                            totalObjects: totalWorkUnits,
                            recordsProcessed: totalRecords,
                            bytesWritten: writer.bytesWritten,
                            fraction: 0.15 + 0.80 * (Double(completedUnits) / Double(totalWorkUnits))
                        ))

                        if let sqlite = driver as? SQLiteDriver {
                            let literalRows = try await sqlite.quotedRows(of: ref, columns: colNames, offset: offset, limit: pageSize)
                            if literalRows.isEmpty { break }
                            var i = 0
                            while i < literalRows.count {
                                let end = min(i + options.batchSize, literalRows.count)
                                let chunk = Array(literalRows[i..<end])
                                try writer.write(SQLBackupFormatter.multiRowInsertFromLiterals(
                                    tableName: sqlName,
                                    columnNames: colNames,
                                    literalRows: chunk,
                                    dialect: .sqlite
                                ))
                                totalRecords += chunk.count
                                i = end
                            }
                            if literalRows.count < pageSize { break }
                            offset += literalRows.count
                        } else {
                            let page = PageRequest(offset: offset, limit: pageSize, filter: "", sort: sortKeys)
                            let res = try await driver.fetch(ref, page: page)
                            if res.rows.isEmpty { break }

                            // Project out generated computed columns while keeping exact ResultColumn metadata
                            let allowedNames = Set(colNames)
                            let keepIndices: [Int]
                            let outCols: [ResultColumn]
                            if !allowedNames.isEmpty && res.columns.count != insertableCols.count {
                                keepIndices = res.columns.enumerated().compactMap { allowedNames.contains($0.element.name) ? $0.offset : nil }
                                outCols = keepIndices.map { res.columns[$0] }
                            } else {
                                keepIndices = Array(res.columns.indices)
                                outCols = res.columns
                            }

                            var i = 0
                            while i < res.rows.count {
                                let end = min(i + options.batchSize, res.rows.count)
                                let slice: [[String?]]
                                if keepIndices.count == res.columns.count {
                                    slice = Array(res.rows[i..<end])
                                } else {
                                    slice = res.rows[i..<end].map { row in
                                        keepIndices.map { $0 < row.count ? row[$0] : nil }
                                    }
                                }
                                try writer.write(SQLBackupFormatter.multiRowInsert(
                                    tableName: sqlName,
                                    columns: outCols,
                                    rows: slice,
                                    dialect: dialect,
                                    overridingSystemValue: hasAlwaysIdentity
                                ))
                                totalRecords += slice.count
                                i = end
                            }
                            if res.rows.count < pageSize { break }
                            offset += res.rows.count
                        }
                    }

                    // PostgreSQL sequence sync so future inserts continue past restored max values
                    if dialect == .postgres, let seqSQL = await pgSequenceResetStatements(driver: driver, table: ref) {
                        for stmt in seqSQL { try writer.writeLine(stmt) }
                    }
                    try writer.writeLine()
                }

                completedUnits += 1
            }

            // Views (after tables & data)
            if options.includeStructure, !viewRefs.isEmpty {
                for ref in viewRefs {
                    try Task.checkCancellation()
                    onProgress?(BackupProgress(
                        phase: L("Exporting views…"),
                        currentObject: ref.displayName,
                        completedObjects: completedUnits,
                        totalObjects: totalWorkUnits,
                        recordsProcessed: totalRecords,
                        bytesWritten: writer.bytesWritten,
                        fraction: 0.15 + 0.80 * (Double(completedUnits) / Double(totalWorkUnits))
                    ))
                    do {
                        let s = try await driver.structure(of: ref)
                        let ddl = s.ddl.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !ddl.isEmpty {
                            try writer.writeLine("-- View: \(ref.displayName)")
                            try writer.writeLine(ddl.hasSuffix(";") ? ddl : ddl + ";")
                            try writer.writeLine()
                        }
                    } catch {
                        warnings.append(L("Skipped view {0}: {1}", ref.displayName, error.localizedDescription))
                    }
                    completedUnits += 1
                }
            }

            // SQLite triggers
            if options.includeStructure, let sqlite = driver as? SQLiteDriver {
                let triggers = (try? await sqlite.triggers(in: options.database)) ?? []
                if !triggers.isEmpty {
                    try writer.writeLine("-- Triggers")
                    for t in triggers { try writer.writeLine(t) }
                    try writer.writeLine()
                }
            }

            // Footer
            switch dialect {
            case .postgres:
                if options.wrapInTransaction { try writer.writeLine("COMMIT;") }
            case .mysql:
                if options.wrapInTransaction { try writer.writeLine("COMMIT;") }
                try writer.writeLine("SET FOREIGN_KEY_CHECKS = 1;")
            case .sqlite:
                if options.wrapInTransaction { try writer.writeLine("COMMIT;") }
                try writer.writeLine("PRAGMA foreign_keys = ON;")
            case .clickhouse:
                break
            }

            onProgress?(BackupProgress(
                phase: L("Finalizing backup file…"),
                completedObjects: totalWorkUnits,
                totalObjects: totalWorkUnits,
                recordsProcessed: totalRecords,
                bytesWritten: writer.bytesWritten,
                fraction: 0.98
            ))
            let finalSize = try writer.finish()
            return BackupSummary(
                fileURL: destinationURL,
                format: .sql,
                compressed: options.compress,
                objectsCount: orderedTables.count + (options.includeStructure ? viewRefs.count : 0),
                recordsCount: totalRecords,
                bytesWritten: finalSize,
                duration: elapsed(),
                warnings: warnings
            )
        } catch {
            writer.abort()
            throw error
        }
    }

    private static func sqlObjectName(_ table: TableRef, dialect: SQLDialect) -> String {
        switch dialect {
        case .postgres:
            return dialect.qualifiedName(table)
        case .mysql, .sqlite:
            // Unqualified names allow restoring into a differently named target database.
            return dialect.quoteIdentifier(table.name)
        case .clickhouse:
            return dialect.quoteIdentifier(table.name)
        }
    }

    private static func pgSequenceResetStatements(driver: SQLDatabaseDriver, table: TableRef) async -> [String]? {
        let schema = table.schema ?? "public"
        let sql = """
            SELECT a.attname, pg_get_serial_sequence(format('%I.%I', n.nspname, c.relname), a.attname)
            FROM pg_attribute a
            JOIN pg_class c ON c.oid = a.attrelid
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = \(SQLDialect.postgres.literal(schema))
              AND c.relname = \(SQLDialect.postgres.literal(table.name))
              AND a.attnum > 0 AND NOT a.attisdropped
            """
        guard let res = try? await driver.execute(sql, database: table.database, schema: nil, maxRows: 200).first else { return nil }
        let qTable = SQLDialect.postgres.qualifiedName(table)
        var out: [String] = []
        for row in res.rows {
            guard row.count >= 2, let col = row[0], let seq = row[1], !seq.isEmpty else { continue }
            let qCol = SQLDialect.postgres.quoteIdentifier(col)
            out.append("SELECT setval(\(SQLDialect.postgres.literal(seq)), COALESCE((SELECT MAX(\(qCol)) FROM \(qTable)), 1), (SELECT COUNT(*) > 0 FROM \(qTable)));")
        }
        return out.isEmpty ? nil : out
    }

    // MARK: - MongoDB Backup (Extended JSON Lines & Shell Script)

    private static func backupMongo(
        driver: MongoDriver,
        options: BackupOptions,
        shellScript: Bool,
        to destinationURL: URL,
        elapsed: () -> TimeInterval,
        onProgress: (@Sendable (BackupProgress) -> Void)?
    ) async throws -> BackupSummary {
        guard options.includeStructure || options.includeData else {
            throw DatabaseError(L("Select at least Structure or Data to back up"))
        }
        let writer = try BackupWriter(destinationURL: destinationURL, compressed: options.compress)
        var warnings: [String] = []
        var totalRecords = 0

        do {
            onProgress?(BackupProgress(phase: L("Listing collections…"), fraction: nil))
            let allMeta = try await driver.listCollectionMetadata(in: options.database)
            let allowedNames: Set<String>? = options.objects.map { Set($0.map(\.name)) }
            let selected = allMeta.filter { item in
                if item.name.hasPrefix("system.") { return false }
                if let allowedNames { return allowedNames.contains(item.name) }
                return true
            }

            if shellScript {
                try writer.writeLine("// WeDB MongoDB Backup")
                try writer.writeLine("// Database: \(options.database)")
                try writer.writeLine("// Generated: \(isoFormatter.string(from: Date()))")
                try writer.writeLine("use \(options.database);")
                try writer.writeLine()
            } else {
                let header: Document = [
                    "_wedb": "mongodb-backup",
                    "version": Int32(1),
                    "database": options.database,
                    "generatedAt": isoFormatter.string(from: Date()),
                ]
                try writer.writeLine(BSONText.extendedJSON(header, pretty: false))
            }

            let total = max(1, selected.count)
            for (idx, item) in selected.enumerated() {
                try Task.checkCancellation()
                onProgress?(BackupProgress(
                    phase: L("Exporting collection…"),
                    currentObject: item.name,
                    completedObjects: idx,
                    totalObjects: total,
                    recordsProcessed: totalRecords,
                    bytesWritten: writer.bytesWritten,
                    fraction: Double(idx) / Double(total)
                ))

                let isView = item.type == "view"
                let indexes: [Document] = (options.includeStructure && !isView)
                    ? ((try? await driver.listRawIndexes(of: item.name, in: options.database)) ?? [])
                    : []

                if shellScript {
                    try writer.writeLine("// Collection: \(item.name)")
                    if options.includeDrop {
                        try writer.writeLine("db.getCollection(\(BSONText.quote(item.name))).drop();")
                    }
                    if options.includeStructure {
                        if item.options.keys.isEmpty {
                            try writer.writeLine("db.createCollection(\(BSONText.quote(item.name)));")
                        } else {
                            try writer.writeLine("db.createCollection(\(BSONText.quote(item.name)), \(BSONText.format(item.options, pretty: false)));")
                        }
                        for idxDoc in indexes {
                            let idxName = idxDoc["name"] as? String ?? ""
                            if idxName == "_id_" { continue }
                            let keyDoc = idxDoc["key"] as? Document ?? Document()
                            var opts = idxDoc
                            _ = opts.removeValue(forKey: "v")
                            _ = opts.removeValue(forKey: "ns")
                            _ = opts.removeValue(forKey: "key")
                            try writer.writeLine("db.getCollection(\(BSONText.quote(item.name))).createIndex(\(BSONText.format(keyDoc, pretty: false)), \(BSONText.format(opts, pretty: false)));")
                        }
                    }
                    if options.includeData && !isView {
                        try await driver.iterateDocuments(of: item.name, in: options.database, batchSize: options.batchSize) { batch in
                            var arr = Document(isArray: true)
                            for d in batch { arr.append(d) }
                            try writer.writeLine("db.getCollection(\(BSONText.quote(item.name))).insertMany(\(BSONText.format(arr, pretty: false)));")
                            totalRecords += batch.count
                            onProgress?(BackupProgress(
                                phase: L("Exporting collection…"),
                                currentObject: item.name,
                                completedObjects: idx,
                                totalObjects: total,
                                recordsProcessed: totalRecords,
                                bytesWritten: writer.bytesWritten,
                                fraction: Double(idx) / Double(total)
                            ))
                        }
                    }
                    try writer.writeLine()
                } else {
                    if options.includeStructure {
                        var idxArr = Document(isArray: true)
                        for idxDoc in indexes {
                            if (idxDoc["name"] as? String) == "_id_" { continue }
                            var clean = idxDoc
                            _ = clean.removeValue(forKey: "v")
                            _ = clean.removeValue(forKey: "ns")
                            idxArr.append(clean)
                        }
                        let metaDoc: Document = [
                            "_wedb": "collection",
                            "name": item.name,
                            "type": item.type,
                            "drop": options.includeDrop,
                            "options": item.options,
                            "indexes": idxArr,
                        ]
                        try writer.writeLine(BSONText.extendedJSON(metaDoc, pretty: false))
                    } else if options.includeDrop {
                        let dropDoc: Document = ["_wedb": "drop", "name": item.name]
                        try writer.writeLine(BSONText.extendedJSON(dropDoc, pretty: false))
                    }

                    if options.includeData && !isView {
                        try await driver.iterateDocuments(of: item.name, in: options.database, batchSize: options.batchSize) { batch in
                            for doc in batch {
                                let record: Document = ["_wedb": "doc", "collection": item.name, "doc": doc]
                                try writer.writeLine(BSONText.extendedJSON(record, pretty: false))
                            }
                            totalRecords += batch.count
                            onProgress?(BackupProgress(
                                phase: L("Exporting collection…"),
                                currentObject: item.name,
                                completedObjects: idx,
                                totalObjects: total,
                                recordsProcessed: totalRecords,
                                bytesWritten: writer.bytesWritten,
                                fraction: Double(idx) / Double(total)
                            ))
                        }
                    }
                }
            }

            if selected.isEmpty {
                warnings.append(L("No collections matched the selected backup scope."))
            }

            let finalSize = try writer.finish()
            return BackupSummary(
                fileURL: destinationURL,
                format: shellScript ? .mongoScript : .mongoNDJSON,
                compressed: options.compress,
                objectsCount: selected.count,
                recordsCount: totalRecords,
                bytesWritten: finalSize,
                duration: elapsed(),
                warnings: warnings
            )
        } catch {
            writer.abort()
            throw error
        }
    }

    // MARK: - Redis Backup

    private static func backupRedis(
        driver: RedisDriver,
        options: BackupOptions,
        to destinationURL: URL,
        elapsed: () -> TimeInterval,
        onProgress: (@Sendable (BackupProgress) -> Void)?
    ) async throws -> BackupSummary {
        let writer = try BackupWriter(destinationURL: destinationURL, compressed: options.compress)
        var warnings: [String] = []
        var totalCommands = 0

        do {
            onProgress?(BackupProgress(phase: L("Scanning keys…"), fraction: nil))
            let keys: [String]
            if let explicit = options.objects {
                keys = explicit.map(\.name)
            } else {
                keys = try await driver.scanAllKeys(in: options.database)
            }

            let dbIdx = RedisDriver.parseDBIndex(options.database) ?? 0
            try writer.writeLine("# WeDB Redis Backup")
            try writer.writeLine("# Database: db\(dbIdx)")
            try writer.writeLine("# Generated: \(isoFormatter.string(from: Date()))")
            try writer.writeLine("SELECT \(dbIdx)")
            try writer.writeLine()

            let total = max(1, keys.count)
            for (idx, key) in keys.enumerated() {
                try Task.checkCancellation()
                onProgress?(BackupProgress(
                    phase: L("Exporting Redis keys…"),
                    currentObject: key,
                    completedObjects: idx,
                    totalObjects: total,
                    recordsProcessed: idx,
                    bytesWritten: writer.bytesWritten,
                    fraction: Double(idx) / Double(total)
                ))
                do {
                    let cmds = try await driver.exportKeyCommands(key, in: options.database, includeDrop: options.includeDrop)
                    for cmd in cmds {
                        try writer.writeLine(cmd)
                        if !cmd.hasPrefix("#") { totalCommands += 1 }
                    }
                } catch {
                    warnings.append(L("Skipped key {0}: {1}", key, error.localizedDescription))
                }
            }

            let finalSize = try writer.finish()
            return BackupSummary(
                fileURL: destinationURL,
                format: .redisScript,
                compressed: options.compress,
                objectsCount: keys.count,
                recordsCount: totalCommands,
                bytesWritten: finalSize,
                duration: elapsed(),
                warnings: warnings
            )
        } catch {
            writer.abort()
            throw error
        }
    }

    // MARK: - Elasticsearch Backup

    private static func backupElasticsearch(
        driver: ElasticsearchDriver,
        options: BackupOptions,
        to destinationURL: URL,
        elapsed: () -> TimeInterval,
        onProgress: (@Sendable (BackupProgress) -> Void)?
    ) async throws -> BackupSummary {
        guard options.includeStructure || options.includeData else {
            throw DatabaseError(L("Select at least Structure or Data to back up"))
        }
        let writer = try BackupWriter(destinationURL: destinationURL, compressed: options.compress)
        var warnings: [String] = []
        var totalDocs = 0

        func compactJSONLine(_ obj: Any) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self)
        }

        do {
            onProgress?(BackupProgress(phase: L("Listing indices…"), fraction: nil))
            let indices: [DBObject]
            if let explicit = options.objects {
                indices = explicit
            } else {
                indices = try await listBackupObjects(driver: driver, database: options.database, schema: nil)
            }

            try writer.writeLine(try compactJSONLine([
                "_wedb": "elasticsearch-backup",
                "version": 1,
                "generatedAt": isoFormatter.string(from: Date()),
            ]))

            let total = max(1, indices.count)
            for (idx, item) in indices.enumerated() {
                try Task.checkCancellation()
                onProgress?(BackupProgress(
                    phase: L("Exporting index…"),
                    currentObject: item.name,
                    completedObjects: idx,
                    totalObjects: total,
                    recordsProcessed: totalDocs,
                    bytesWritten: writer.bytesWritten,
                    fraction: Double(idx) / Double(total)
                ))

                if options.includeStructure {
                    do {
                        let def = try await driver.indexExportDefinition(item.name)
                        try writer.writeLine(try compactJSONLine([
                            "_wedb": "index",
                            "index": item.name,
                            "drop": options.includeDrop,
                            "settings": def.settings,
                            "mappings": def.mappings,
                        ]))
                    } catch {
                        warnings.append(L("Skipped settings for {0}: {1}", item.name, error.localizedDescription))
                    }
                }

                if options.includeData {
                    try await driver.iterateDocuments(of: item.name, batchSize: options.batchSize) { batch in
                        for doc in batch {
                            try writer.writeLine(try compactJSONLine([
                                "_wedb": "doc",
                                "index": item.name,
                                "_id": doc.id,
                                "_source": doc.source,
                            ]))
                        }
                        totalDocs += batch.count
                        onProgress?(BackupProgress(
                            phase: L("Exporting index…"),
                            currentObject: item.name,
                            completedObjects: idx,
                            totalObjects: total,
                            recordsProcessed: totalDocs,
                            bytesWritten: writer.bytesWritten,
                            fraction: Double(idx) / Double(total)
                        ))
                    }
                }
            }

            let finalSize = try writer.finish()
            return BackupSummary(
                fileURL: destinationURL,
                format: .esNDJSON,
                compressed: options.compress,
                objectsCount: indices.count,
                recordsCount: totalDocs,
                bytesWritten: finalSize,
                duration: elapsed(),
                warnings: warnings
            )
        } catch {
            writer.abort()
            throw error
        }
    }

    // MARK: - Restore Entry Point

    public static func restore(
        driver: DatabaseDriver,
        from sourceURL: URL,
        options: RestoreOptions,
        onProgress: (@Sendable (BackupProgress) -> Void)? = nil
    ) async throws -> RestoreSummary {
        if driver.config.readOnly {
            throw DatabaseError(L("This connection is read-only"))
        }
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> TimeInterval {
            Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        }

        let detected = detectBackupFile(url: sourceURL, kind: driver.config.kind)
        switch detected {
        case .sqliteBinary:
            guard let sqlite = driver as? SQLiteDriver else {
                throw DatabaseError(L("SQLite binary restore is only available for SQLite connections"))
            }
            let cancelFlag = CancelFlag()
            try await withTaskCancellationHandler {
                try await sqlite.binaryRestore(
                    from: sourceURL,
                    database: options.database.isEmpty ? "main" : options.database,
                    isCancelled: { cancelFlag.isCancelled },
                    onProgress: { done, total in
                        let frac = total > 0 ? min(1.0, Double(done) / Double(total)) : nil
                        onProgress?(BackupProgress(
                            phase: L("Restoring SQLite pages…"),
                            currentObject: sourceURL.lastPathComponent,
                            completedObjects: done,
                            totalObjects: total,
                            recordsProcessed: done,
                            fraction: frac
                        ))
                    }
                )
            } onCancel: {
                cancelFlag.cancel()
            }
            let objCount = (try? await sqlite.objects(in: options.database.isEmpty ? "main" : options.database, schema: nil).count) ?? 0
            return RestoreSummary(fileURL: sourceURL, statementsExecuted: 1, objectsRestored: objCount, recordsRestored: 0, duration: elapsed())

        case .sql:
            guard let sqlDriver = driver as? SQLDatabaseDriver else {
                throw DatabaseError(L("SQL restore is only supported for SQL databases"))
            }
            return try await restoreSQL(driver: sqlDriver, from: sourceURL, options: options, elapsed: elapsed, onProgress: onProgress)

        case .mongoNDJSON:
            guard let mongo = driver as? MongoDriver else {
                throw DatabaseError(L("MongoDB restore is only available for MongoDB connections"))
            }
            return try await restoreMongoNDJSON(driver: mongo, from: sourceURL, options: options, elapsed: elapsed, onProgress: onProgress)

        case .mongoScript:
            guard let mongo = driver as? MongoDriver else {
                throw DatabaseError(L("MongoDB restore is only available for MongoDB connections"))
            }
            return try await restoreMongoScript(driver: mongo, from: sourceURL, options: options, elapsed: elapsed, onProgress: onProgress)

        case .redisScript:
            guard let redis = driver as? RedisDriver else {
                throw DatabaseError(L("Redis restore is only available for Redis connections"))
            }
            return try await restoreRedis(driver: redis, from: sourceURL, options: options, elapsed: elapsed, onProgress: onProgress)

        case .esNDJSON:
            guard let es = driver as? ElasticsearchDriver else {
                throw DatabaseError(L("Elasticsearch restore is only available for Elasticsearch connections"))
            }
            return try await restoreElasticsearch(driver: es, from: sourceURL, options: options, elapsed: elapsed, onProgress: onProgress)
        }
    }

    // MARK: - SQL Restore

    private static func restoreSQL(
        driver: SQLDatabaseDriver,
        from sourceURL: URL,
        options: RestoreOptions,
        elapsed: () -> TimeInterval,
        onProgress: (@Sendable (BackupProgress) -> Void)?
    ) async throws -> RestoreSummary {
        onProgress?(BackupProgress(phase: L("Reading SQL backup…"), currentObject: sourceURL.lastPathComponent))
        let script = try BackupReader.readAllText(from: sourceURL)
        try Task.checkCancellation()

        let statements = SQLSplitter.split(script, dialect: driver.dialect)
        guard !statements.isEmpty else {
            throw DatabaseError(L("The backup file contains no SQL statements"))
        }

        // Set Postgres search_path once up front rather than before every statement inside a transaction.
        if driver.dialect == .postgres, let schema = options.schema, !schema.isEmpty {
            _ = try await driver.execute("SET search_path TO \(SQLDialect.postgres.quoteIdentifier(schema)), public", database: options.database, schema: nil, maxRows: 1)
        }

        var executed = 0
        var objects = 0
        var records = 0
        var errors: [String] = []
        var inTransaction = false
        let total = statements.count

        for (idx, stmt) in statements.enumerated() {
            try Task.checkCancellation()
            let kw = SQLSplitter.leadingKeyword(stmt)
            // When continuing past errors, skip BEGIN/COMMIT wrappers so one failing statement doesn't abort the rest on Postgres.
            if !options.stopOnError && (kw == "BEGIN" || kw == "START" || kw == "COMMIT") {
                continue
            }
            if kw == "BEGIN" || kw == "START" { inTransaction = true }
            if kw == "COMMIT" || kw == "ROLLBACK" { inTransaction = false }

            if idx % 5 == 0 || idx == total - 1 {
                onProgress?(BackupProgress(
                    phase: L("Executing SQL statements…"),
                    currentObject: "\(idx + 1) / \(total)",
                    completedObjects: idx,
                    totalObjects: total,
                    recordsProcessed: records,
                    fraction: Double(idx) / Double(total)
                ))
            }

            do {
                let res = try await driver.execute(stmt, database: options.database, schema: nil, maxRows: 1)
                executed += 1
                if kw == "CREATE" { objects += 1 }
                if kw == "INSERT" {
                    let affected = res.reduce(0) { $0 + ($1.affectedRows ?? 0) }
                    records += max(affected, 1)
                }
            } catch {
                let msg = "#\(idx + 1): \(error.localizedDescription)"
                if options.stopOnError {
                    if inTransaction {
                        _ = try? await driver.execute("ROLLBACK", database: options.database, schema: nil, maxRows: 1)
                    }
                    throw DatabaseError(L("Restore failed at statement {0}", idx + 1), detail: error.localizedDescription)
                }
                errors.append(msg)
            }
        }

        return RestoreSummary(
            fileURL: sourceURL,
            statementsExecuted: executed,
            objectsRestored: objects,
            recordsRestored: records,
            duration: elapsed(),
            errors: errors
        )
    }

    // MARK: - MongoDB Restore

    private static func restoreMongoNDJSON(
        driver: MongoDriver,
        from sourceURL: URL,
        options: RestoreOptions,
        elapsed: () -> TimeInterval,
        onProgress: (@Sendable (BackupProgress) -> Void)?
    ) async throws -> RestoreSummary {
        var executed = 0
        var objects = Set<String>()
        var records = 0
        var errors: [String] = []
        var pendingCollection = ""
        var pendingDocs: [Document] = []
        let batchLimit = 500

        func flushBatch() async throws {
            guard !pendingCollection.isEmpty, !pendingDocs.isEmpty else { return }
            let col = pendingCollection
            let batch = pendingDocs
            pendingDocs.removeAll(keepingCapacity: true)
            do {
                let n = try await driver.insertDocumentBatch(batch, into: col, database: options.database, ordered: options.stopOnError)
                records += n
                executed += 1
                objects.insert(col)
            } catch {
                if options.stopOnError { throw error }
                errors.append("\(col): \(error.localizedDescription)")
            }
        }

        var lineNo = 0
        try await BackupReader.forEachLine(in: sourceURL) { rawLine in
            lineNo += 1
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { return }
            let doc: Document
            do {
                doc = try ShellParser.parseDocument(line)
            } catch {
                if options.stopOnError {
                    throw DatabaseError(L("Invalid backup record on line {0}", lineNo), detail: error.localizedDescription)
                }
                errors.append("Line \(lineNo): \(error.localizedDescription)")
                return
            }

            let kind = doc["_wedb"] as? String
            switch kind {
            case "mongodb-backup":
                return

            case "drop":
                try await flushBatch()
                if let name = doc["name"] as? String {
                    _ = try? await driver.drop(TableRef(database: options.database, schema: nil, name: name, kind: .collection))
                    executed += 1
                }

            case "collection":
                try await flushBatch()
                guard let name = doc["name"] as? String else { return }
                let collType = doc["type"] as? String ?? "collection"
                if collType == "view" { return }
                let opts = doc["options"] as? Document ?? Document()
                let dropFirst = options.dropExisting || (doc["drop"] as? Bool == true)
                onProgress?(BackupProgress(phase: L("Restoring collection…"), currentObject: name, completedObjects: objects.count, recordsProcessed: records))
                do {
                    try await driver.restoreCollection(name: name, database: options.database, options: opts, dropFirst: dropFirst)
                    if let idxArr = doc["indexes"] as? Document {
                        let indexes = idxArr.values.compactMap { $0 as? Document }
                        if !indexes.isEmpty {
                            try await driver.restoreIndexes(of: name, database: options.database, indexes: indexes)
                        }
                    }
                    objects.insert(name)
                    executed += 1
                } catch {
                    if options.stopOnError { throw error }
                    errors.append("\(name): \(error.localizedDescription)")
                }

            case "doc":
                guard let col = doc["collection"] as? String, let inner = doc["doc"] as? Document else { return }
                if col != pendingCollection {
                    try await flushBatch()
                    pendingCollection = col
                }
                pendingDocs.append(inner)
                if pendingDocs.count >= batchLimit {
                    try await flushBatch()
                    onProgress?(BackupProgress(phase: L("Restoring documents…"), currentObject: col, completedObjects: objects.count, recordsProcessed: records))
                }

            default:
                // Allow restoring plain NDJSON documents into a collection named after the file if not a WeDB envelope.
                let baseURL = sourceURL.pathExtension.lowercased() == "gz" ? sourceURL.deletingPathExtension() : sourceURL
                let fallbackCol = baseURL.deletingPathExtension().lastPathComponent
                if fallbackCol != pendingCollection {
                    try await flushBatch()
                    pendingCollection = fallbackCol
                }
                pendingDocs.append(doc)
                if pendingDocs.count >= batchLimit {
                    try await flushBatch()
                }
            }
        }
        try await flushBatch()

        return RestoreSummary(
            fileURL: sourceURL,
            statementsExecuted: executed,
            objectsRestored: objects.count,
            recordsRestored: records,
            duration: elapsed(),
            errors: errors
        )
    }

    private static func restoreMongoScript(
        driver: MongoDriver,
        from sourceURL: URL,
        options: RestoreOptions,
        elapsed: () -> TimeInterval,
        onProgress: (@Sendable (BackupProgress) -> Void)?
    ) async throws -> RestoreSummary {
        onProgress?(BackupProgress(phase: L("Reading MongoDB script…"), currentObject: sourceURL.lastPathComponent))
        let text = try BackupReader.readAllText(from: sourceURL)
        let statements = try ShellParser.parseScript(text)
        var executed = 0
        var errors: [String] = []
        let total = max(1, statements.count)

        for (idx, pair) in statements.enumerated() {
            try Task.checkCancellation()
            onProgress?(BackupProgress(
                phase: L("Executing MongoDB script…"),
                currentObject: "\(idx + 1) / \(total)",
                completedObjects: idx,
                totalObjects: total,
                recordsProcessed: executed,
                fraction: Double(idx) / Double(total)
            ))
            do {
                _ = try await driver.execute(pair.source, database: options.database, schema: nil, maxRows: 1)
                executed += 1
            } catch {
                if options.stopOnError {
                    throw DatabaseError(L("Restore failed at statement {0}", idx + 1), detail: error.localizedDescription)
                }
                errors.append("#\(idx + 1): \(error.localizedDescription)")
            }
        }
        return RestoreSummary(fileURL: sourceURL, statementsExecuted: executed, objectsRestored: 0, recordsRestored: executed, duration: elapsed(), errors: errors)
    }

    // MARK: - Redis Restore

    private static func restoreRedis(
        driver: RedisDriver,
        from sourceURL: URL,
        options: RestoreOptions,
        elapsed: () -> TimeInterval,
        onProgress: (@Sendable (BackupProgress) -> Void)?
    ) async throws -> RestoreSummary {
        var targetDB = options.database
        if options.dropExisting {
            try await driver.dropDatabase(targetDB)
        }
        var executed = 0
        var keys = Set<String>()
        var errors: [String] = []
        var lineNo = 0

        try await BackupReader.forEachLine(in: sourceURL) { rawLine in
            lineNo += 1
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { return }
            let args: [String]
            do {
                args = try RedisCommandParser.tokenize(line)
            } catch {
                if options.stopOnError {
                    throw DatabaseError(L("Restore failed on line {0}", lineNo), detail: error.localizedDescription)
                }
                errors.append("Line \(lineNo): \(error.localizedDescription)")
                return
            }
            guard !args.isEmpty else { return }
            let cmd = args[0].uppercased()
            if cmd == "SELECT", args.count >= 2, let idx = RedisDriver.parseDBIndex(args[1]) {
                // Honor the user's chosen target database if explicitly specified; otherwise adopt SELECT from the file.
                if options.database.isEmpty { targetDB = "db\(idx)" }
                return
            }
            do {
                try await driver.executeRestoreCommand(args, database: targetDB)
                executed += 1
                if args.count >= 2, cmd != "PEXPIRE", cmd != "EXPIRE", cmd != "DEL" {
                    keys.insert(args[1])
                }
                if executed % 50 == 0 {
                    onProgress?(BackupProgress(phase: L("Restoring Redis keys…"), currentObject: args.count > 1 ? args[1] : "", completedObjects: keys.count, recordsProcessed: executed))
                }
            } catch {
                if options.stopOnError {
                    throw DatabaseError(L("Restore failed on line {0}", lineNo), detail: error.localizedDescription)
                }
                errors.append("Line \(lineNo): \(error.localizedDescription)")
            }
        }

        return RestoreSummary(
            fileURL: sourceURL,
            statementsExecuted: executed,
            objectsRestored: keys.count,
            recordsRestored: executed,
            duration: elapsed(),
            errors: errors
        )
    }

    // MARK: - Elasticsearch Restore

    private static func restoreElasticsearch(
        driver: ElasticsearchDriver,
        from sourceURL: URL,
        options: RestoreOptions,
        elapsed: () -> TimeInterval,
        onProgress: (@Sendable (BackupProgress) -> Void)?
    ) async throws -> RestoreSummary {
        var executed = 0
        var restoredIndices = Set<String>()
        var records = 0
        var errors: [String] = []
        var pendingIndex = ""
        var pendingDocs: [(id: String?, source: [String: Any])] = []
        let batchLimit = 500

        func flushBatch() async throws {
            guard !pendingIndex.isEmpty, !pendingDocs.isEmpty else { return }
            let idx = pendingIndex
            let batch = pendingDocs
            pendingDocs.removeAll(keepingCapacity: true)
            do {
                let n = try await driver.bulkIndex(into: idx, docs: batch)
                records += n
                executed += 1
                restoredIndices.insert(idx)
            } catch {
                if options.stopOnError { throw error }
                errors.append("\(idx): \(error.localizedDescription)")
            }
        }

        var lineNo = 0
        try await BackupReader.forEachLine(in: sourceURL) { rawLine in
            lineNo += 1
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { return }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                if options.stopOnError {
                    throw DatabaseError(L("Invalid JSON on line {0}", lineNo))
                }
                errors.append("Line \(lineNo): Invalid JSON")
                return
            }

            let kind = obj["_wedb"] as? String
            switch kind {
            case "elasticsearch-backup":
                return

            case "index":
                try await flushBatch()
                guard let name = obj["index"] as? String, !name.isEmpty else { return }
                let settings = obj["settings"] as? [String: Any] ?? [:]
                let mappings = obj["mappings"] as? [String: Any] ?? [:]
                let dropFirst = options.dropExisting || (obj["drop"] as? Bool == true)
                onProgress?(BackupProgress(phase: L("Restoring index…"), currentObject: name, completedObjects: restoredIndices.count, recordsProcessed: records))
                do {
                    try await driver.restoreIndex(name, settings: settings, mappings: mappings, dropFirst: dropFirst)
                    restoredIndices.insert(name)
                    executed += 1
                } catch {
                    if options.stopOnError { throw error }
                    errors.append("\(name): \(error.localizedDescription)")
                }

            case "doc":
                guard let name = obj["index"] as? String, !name.isEmpty else { return }
                let id = obj["_id"] as? String
                let src = obj["_source"] as? [String: Any] ?? [:]
                if name != pendingIndex {
                    try await flushBatch()
                    pendingIndex = name
                }
                pendingDocs.append((id: id, source: src))
                if pendingDocs.count >= batchLimit {
                    try await flushBatch()
                    onProgress?(BackupProgress(phase: L("Restoring documents…"), currentObject: name, completedObjects: restoredIndices.count, recordsProcessed: records))
                }

            default:
                break
            }
        }
        try await flushBatch()

        return RestoreSummary(
            fileURL: sourceURL,
            statementsExecuted: executed,
            objectsRestored: restoredIndices.count,
            recordsRestored: records,
            duration: elapsed(),
            errors: errors
        )
    }
}

private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}
