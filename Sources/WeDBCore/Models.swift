import Foundation

public enum DatabaseKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case postgres
    case mysql
    case mariadb
    case sqlite
    case clickhouse
    case mongodb
    case redis
    case elasticsearch

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .postgres: return "PostgreSQL"
        case .mysql: return "MySQL"
        case .mariadb: return "MariaDB"
        case .sqlite: return "SQLite"
        case .clickhouse: return "ClickHouse"
        case .mongodb: return "MongoDB"
        case .redis: return "Redis"
        case .elasticsearch: return "Elasticsearch"
        }
    }

    public var defaultPort: Int {
        switch self {
        case .postgres: return 5432
        case .mysql, .mariadb: return 3306
        case .sqlite: return 0
        case .clickhouse: return 8123
        case .mongodb: return 27017
        case .redis: return 6379
        case .elasticsearch: return 9200
        }
    }

    public var defaultUser: String {
        switch self {
        case .postgres: return "postgres"
        case .mysql, .mariadb: return "root"
        case .clickhouse: return "default"
        case .sqlite, .mongodb, .redis, .elasticsearch: return ""
        }
    }

    public var isSQL: Bool {
        switch self {
        case .postgres, .mysql, .mariadb, .sqlite, .clickhouse: return true
        case .mongodb, .redis, .elasticsearch: return false
        }
    }

    public var isFileBased: Bool { self == .sqlite }
    public var supportsSchemas: Bool { self == .postgres }
    public var isDocumentStore: Bool { self == .mongodb || self == .elasticsearch }
}

public enum SSLMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case disable
    case prefer
    case require
    case verifyFull

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .disable: return L("Disable")
        case .prefer: return L("Prefer")
        case .require: return L("Require (no verify)")
        case .verifyFull: return L("Verify Full")
        }
    }
}

public struct ConnectionConfig: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: DatabaseKind
    public var host: String
    public var port: Int
    public var username: String
    public var database: String
    public var sslMode: SSLMode
    public var group: String
    public var colorTag: String
    /// Optional full URI (used for MongoDB replica sets / SRV). Overrides host/port when set.
    public var uri: String
    public var authSource: String
    public var readOnly: Bool
    public var connectTimeout: Int
    public var savePassword: Bool
    public var createdAt: Date

    /// Password is never encoded; the app keeps it in the Keychain.
    public var password: String = ""

    enum CodingKeys: String, CodingKey {
        case id, name, kind, host, port, username, database, sslMode, group, colorTag, uri, authSource, readOnly, connectTimeout, savePassword, createdAt
    }

    public init(
        id: UUID = UUID(),
        name: String = "",
        kind: DatabaseKind = .postgres,
        host: String = "127.0.0.1",
        port: Int? = nil,
        username: String? = nil,
        password: String = "",
        database: String = "",
        sslMode: SSLMode = .disable,
        group: String = "",
        colorTag: String = "none",
        uri: String = "",
        authSource: String = "",
        readOnly: Bool = false,
        connectTimeout: Int = 10,
        savePassword: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.host = host
        self.port = port ?? kind.defaultPort
        self.username = username ?? kind.defaultUser
        self.password = password
        self.database = database
        self.sslMode = sslMode
        self.group = group
        self.colorTag = colorTag
        self.uri = uri
        self.authSource = authSource
        self.readOnly = readOnly
        self.connectTimeout = connectTimeout
        self.savePassword = savePassword
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        kind = try c.decode(DatabaseKind.self, forKey: .kind)
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? "127.0.0.1"
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? kind.defaultPort
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        database = try c.decodeIfPresent(String.self, forKey: .database) ?? ""
        sslMode = try c.decodeIfPresent(SSLMode.self, forKey: .sslMode) ?? .disable
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        colorTag = try c.decodeIfPresent(String.self, forKey: .colorTag) ?? "none"
        uri = try c.decodeIfPresent(String.self, forKey: .uri) ?? ""
        authSource = try c.decodeIfPresent(String.self, forKey: .authSource) ?? ""
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        connectTimeout = try c.decodeIfPresent(Int.self, forKey: .connectTimeout) ?? 10
        savePassword = try c.decodeIfPresent(Bool.self, forKey: .savePassword) ?? true
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    public var displayName: String {
        if !name.isEmpty { return name }
        if kind == .sqlite {
            if database.isEmpty { return "SQLite" }
            if database == ":memory:" { return ":memory:" }
            return URL(fileURLWithPath: database).lastPathComponent
        }
        if !uri.isEmpty { return ConnectionURLParser.extractCredentials(fromURI: uri).uri }
        return "\(host):\(port)"
    }

    /// Database to connect to when none is specified.
    public var effectiveDatabase: String {
        if !database.isEmpty { return database }
        switch kind {
        case .postgres: return "postgres"
        case .mysql, .mariadb, .sqlite, .elasticsearch: return ""
        case .clickhouse: return "default"
        case .mongodb: return "admin"
        case .redis: return "0"
        }
    }
}

public enum DBObjectKind: String, Codable, Sendable {
    case table
    case view
    case materializedView
    case collection
    case systemCollection
    case index
    case key

    public var displayName: String {
        switch self {
        case .table: return L("Table")
        case .view: return L("View")
        case .materializedView: return L("Materialized View")
        case .collection: return L("Collection")
        case .systemCollection: return L("System Collection")
        case .index: return L("Index")
        case .key: return L("Key")
        }
    }

    public var isView: Bool { self == .view || self == .materializedView }
}

public struct DBObject: Hashable, Identifiable, Sendable {
    public var name: String
    public var kind: DBObjectKind
    public var schema: String?
    public var comment: String?
    public var rowEstimate: Int?

    public var id: String { "\(schema ?? "")::\(name)" }

    public init(name: String, kind: DBObjectKind, schema: String? = nil, comment: String? = nil, rowEstimate: Int? = nil) {
        self.name = name
        self.kind = kind
        self.schema = schema
        self.comment = comment
        self.rowEstimate = rowEstimate
    }
}

public struct TableRef: Hashable, Codable, Sendable {
    public var database: String
    public var schema: String?
    public var name: String
    public var kind: DBObjectKind

    public init(database: String, schema: String?, name: String, kind: DBObjectKind) {
        self.database = database
        self.schema = schema
        self.name = name
        self.kind = kind
    }

    public var displayName: String {
        if let schema, !schema.isEmpty { return "\(schema).\(name)" }
        return name
    }
}

public struct ColumnInfo: Hashable, Identifiable, Sendable {
    public var name: String
    public var dataType: String
    public var nullable: Bool
    public var defaultValue: String?
    public var isPrimaryKey: Bool
    public var extra: String
    public var comment: String

    public var id: String { name }

    public init(name: String, dataType: String, nullable: Bool = true, defaultValue: String? = nil, isPrimaryKey: Bool = false, extra: String = "", comment: String = "") {
        self.name = name
        self.dataType = dataType
        self.nullable = nullable
        self.defaultValue = defaultValue
        self.isPrimaryKey = isPrimaryKey
        self.extra = extra
        self.comment = comment
    }
}

public struct IndexInfo: Hashable, Identifiable, Sendable {
    public var name: String
    public var columns: [String]
    public var isUnique: Bool
    public var isPrimary: Bool
    public var definition: String
    public var isConstraint: Bool

    public var id: String { name }

    public init(name: String, columns: [String], isUnique: Bool, isPrimary: Bool, definition: String = "", isConstraint: Bool = false) {
        self.name = name
        self.columns = columns
        self.isUnique = isUnique
        self.isPrimary = isPrimary
        self.definition = definition
        self.isConstraint = isConstraint
    }
}

public struct ForeignKeyInfo: Hashable, Identifiable, Sendable {
    public var name: String
    public var columns: [String]
    public var referencedTable: String
    public var referencedColumns: [String]
    public var onUpdate: String
    public var onDelete: String

    public var id: String { name }

    public init(name: String, columns: [String], referencedTable: String, referencedColumns: [String], onUpdate: String = "", onDelete: String = "") {
        self.name = name
        self.columns = columns
        self.referencedTable = referencedTable
        self.referencedColumns = referencedColumns
        self.onUpdate = onUpdate
        self.onDelete = onDelete
    }
}

public struct TableStructure: Sendable {
    public var columns: [ColumnInfo]
    public var indexes: [IndexInfo]
    public var foreignKeys: [ForeignKeyInfo]
    public var ddl: String

    public init(columns: [ColumnInfo] = [], indexes: [IndexInfo] = [], foreignKeys: [ForeignKeyInfo] = [], ddl: String = "") {
        self.columns = columns
        self.indexes = indexes
        self.foreignKeys = foreignKeys
        self.ddl = ddl
    }

    public var primaryKey: [String] {
        if let pk = indexes.first(where: { $0.isPrimary }) { return pk.columns }
        return columns.filter(\.isPrimaryKey).map(\.name)
    }
}

public struct ResultColumn: Hashable, Sendable {
    public var name: String
    public var typeName: String

    public init(name: String, typeName: String = "") {
        self.name = name
        self.typeName = typeName
    }
}

public struct QueryResult: Identifiable, Sendable {
    public let id = UUID()
    public var statement: String
    public var columns: [ResultColumn]
    /// `nil` cells are SQL NULL.
    public var rows: [[String?]]
    public var affectedRows: Int?
    public var message: String?
    public var duration: TimeInterval
    public var isTruncated: Bool
    /// MongoDB only: the full document of each row in shell syntax.
    public var documents: [String]?

    public init(statement: String = "", columns: [ResultColumn] = [], rows: [[String?]] = [], affectedRows: Int? = nil, message: String? = nil, duration: TimeInterval = 0, isTruncated: Bool = false, documents: [String]? = nil) {
        self.statement = statement
        self.columns = columns
        self.rows = rows
        self.affectedRows = affectedRows
        self.message = message
        self.duration = duration
        self.isTruncated = isTruncated
        self.documents = documents
    }

    public var hasResultSet: Bool { !columns.isEmpty }

    public var summary: String {
        var parts: [String] = []
        if hasResultSet {
            let count = rows.count == 1 ? L("{0} row", rows.count) : L("{0} rows", rows.count)
            parts.append(isTruncated ? L("{0} (truncated)", count) : count)
        }
        if let affectedRows, !hasResultSet {
            parts.append(affectedRows == 1 ? L("{0} row affected", affectedRows) : L("{0} rows affected", affectedRows))
        }
        if let message, !message.isEmpty { parts.append(message) }
        parts.append(String(format: "%.0f ms", duration * 1000))
        return parts.joined(separator: " · ")
    }
}

public struct SortKey: Hashable, Codable, Sendable {
    public var column: String
    public var ascending: Bool

    public init(column: String, ascending: Bool) {
        self.column = column
        self.ascending = ascending
    }
}

public struct PageRequest: Sendable {
    public var offset: Int
    public var limit: Int
    /// SQL: a WHERE expression. MongoDB: a filter document in shell syntax.
    public var filter: String
    public var sort: [SortKey]
    /// MongoDB only: projection document in shell syntax.
    public var projection: String

    public init(offset: Int = 0, limit: Int = 200, filter: String = "", sort: [SortKey] = [], projection: String = "") {
        self.offset = offset
        self.limit = limit
        self.filter = filter
        self.sort = sort
        self.projection = projection
    }
}

public struct DatabaseError: LocalizedError, Sendable {
    public var message: String
    public var detail: String?

    public init(_ message: String, detail: String? = nil) {
        self.message = message
        self.detail = detail
    }

    public var errorDescription: String? {
        if let detail, !detail.isEmpty { return "\(message)\n\(detail)" }
        return message
    }
}
