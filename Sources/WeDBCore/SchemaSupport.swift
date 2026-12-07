import Foundation

/// Draft model for creating or altering a SQL table column.
public struct ColumnDraft: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var dataType: String
    public var nullable: Bool
    public var defaultValue: String
    public var isPrimaryKey: Bool
    public var autoIncrement: Bool
    public var comment: String
    public var extra: String

    public init(
        id: UUID = UUID(),
        name: String = "",
        dataType: String = "",
        nullable: Bool = true,
        defaultValue: String = "",
        isPrimaryKey: Bool = false,
        autoIncrement: Bool = false,
        comment: String = "",
        extra: String = ""
    ) {
        self.id = id
        self.name = name
        self.dataType = dataType
        self.nullable = nullable
        self.defaultValue = defaultValue
        self.isPrimaryKey = isPrimaryKey
        self.autoIncrement = autoIncrement
        self.comment = comment
        self.extra = extra
    }

    public static func from(_ info: ColumnInfo, dialect: SQLDialect) -> ColumnDraft {
        let autoInc = info.extra.localizedCaseInsensitiveContains("auto_increment")
        let formattedDefault: String
        switch dialect {
        case .postgres, .sqlite, .clickhouse:
            formattedDefault = info.defaultValue ?? ""
        case .mysql:
            formattedDefault = SQLSchemaBuilder.formatMySQLStoredDefault(info.defaultValue, dataType: info.dataType, extra: info.extra)
        }
        return ColumnDraft(
            name: info.name,
            dataType: info.dataType,
            nullable: info.nullable,
            defaultValue: formattedDefault,
            isPrimaryKey: info.isPrimaryKey,
            autoIncrement: autoInc,
            comment: info.comment,
            extra: info.extra
        )
    }
}

/// Draft model for creating a new SQL table.
public struct TableDraft: Hashable, Sendable {
    public var name: String
    public var columns: [ColumnDraft]
    public var comment: String

    public init(name: String = "", columns: [ColumnDraft] = [], comment: String = "") {
        self.name = name
        self.columns = columns
        self.comment = comment
    }
}

/// Draft model for creating an index on a SQL table.
public struct IndexDraft: Hashable, Sendable {
    public var name: String
    public var columns: [String]
    public var isUnique: Bool
    public var method: String

    public init(name: String = "", columns: [String] = [], isUnique: Bool = false, method: String = "") {
        self.name = name
        self.columns = columns
        self.isUnique = isUnique
        self.method = method
    }
}

/// Draft model for creating a foreign key constraint on a SQL table.
public struct ForeignKeyDraft: Hashable, Sendable {
    public var name: String
    public var columns: [String]
    public var referencedTable: String
    public var referencedColumns: [String]
    public var onUpdate: String
    public var onDelete: String

    public init(
        name: String = "",
        columns: [String] = [],
        referencedTable: String = "",
        referencedColumns: [String] = [],
        onUpdate: String = "NO ACTION",
        onDelete: String = "NO ACTION"
    ) {
        self.name = name
        self.columns = columns
        self.referencedTable = referencedTable
        self.referencedColumns = referencedColumns
        self.onUpdate = onUpdate
        self.onDelete = onDelete
    }
}

/// Draft model for creating a MongoDB index.
public struct MongoIndexKeyDraft: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var field: String
    /// Typically `1` (ascending) or `-1` (descending).
    public var direction: Int32

    public init(id: UUID = UUID(), field: String = "", direction: Int32 = 1) {
        self.id = id
        self.field = field
        self.direction = direction
    }
}

public enum SQLSchemaBuilder {
    public static let fkActions: [String] = ["NO ACTION", "RESTRICT", "CASCADE", "SET NULL", "SET DEFAULT"]
    public static let postgresIndexMethods: [String] = ["", "btree", "hash", "gin", "gist", "brin"]

    public static func suggestedTypes(for dialect: SQLDialect) -> [String] {
        switch dialect {
        case .postgres:
            return [
                "integer", "bigint", "smallint", "serial", "bigserial",
                "text", "varchar(255)", "char(1)",
                "boolean", "numeric(10,2)", "double precision",
                "timestamp", "timestamptz", "date", "time",
                "jsonb", "json", "uuid", "bytea",
            ]
        case .mysql:
            return [
                "INT", "BIGINT", "SMALLINT", "TINYINT(1)",
                "VARCHAR(255)", "TEXT", "MEDIUMTEXT", "CHAR(36)",
                "DECIMAL(10,2)", "DOUBLE", "FLOAT",
                "DATETIME", "TIMESTAMP", "DATE", "TIME",
                "JSON", "BLOB", "VARBINARY(255)",
            ]
        case .sqlite:
            return [
                "INTEGER", "TEXT", "REAL", "BLOB", "NUMERIC",
                "VARCHAR(255)", "BOOLEAN", "DATETIME", "DATE", "JSON",
            ]
        case .clickhouse:
            return [
                "UInt64", "UInt32", "Int64", "Int32", "Float64", "Decimal(18, 2)",
                "String", "LowCardinality(String)", "Bool",
                "Date", "Date32", "DateTime", "DateTime64(3)",
                "UUID", "Nullable(String)", "Array(String)", "JSON",
            ]
        }
    }

    public static func defaultPrimaryKeyColumn(for dialect: SQLDialect) -> ColumnDraft {
        switch dialect {
        case .postgres:
            return ColumnDraft(name: "id", dataType: "bigserial", nullable: false, isPrimaryKey: true)
        case .mysql:
            return ColumnDraft(name: "id", dataType: "BIGINT", nullable: false, isPrimaryKey: true, autoIncrement: true)
        case .sqlite:
            return ColumnDraft(name: "id", dataType: "INTEGER", nullable: false, isPrimaryKey: true, autoIncrement: true)
        case .clickhouse:
            return ColumnDraft(name: "id", dataType: "UInt64", nullable: false, isPrimaryKey: true)
        }
    }

    // MARK: - Create Table

    public static func createTable(_ draft: TableDraft, database: String, schema: String?, dialect: SQLDialect) -> [String] {
        let tableName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tableName.isEmpty else { return [] }
        let validCols = draft.columns.filter {
            !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.dataType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !validCols.isEmpty else { return [] }

        let ref = TableRef(database: database, schema: schema, name: tableName, kind: .table)
        let qTable = dialect.qualifiedName(ref)

        let pkCols = validCols.filter(\.isPrimaryKey).map { dialect.quoteIdentifier($0.name.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let inlineSQLiteAutoInc = dialect == .sqlite && pkCols.count == 1 && validCols.first(where: \.isPrimaryKey)?.autoIncrement == true

        var lines: [String] = validCols.map { col in
            let colName = col.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if inlineSQLiteAutoInc && col.isPrimaryKey {
                return "    \(dialect.quoteIdentifier(colName)) INTEGER PRIMARY KEY AUTOINCREMENT"
            }
            let def = columnDefinition(col, dialect: dialect, forceNotNull: col.isPrimaryKey)
            return "    \(dialect.quoteIdentifier(colName)) \(def)"
        }

        if !pkCols.isEmpty && !inlineSQLiteAutoInc && dialect != .clickhouse {
            lines.append("    PRIMARY KEY (\(pkCols.joined(separator: ", ")))")
        }

        var createSQL = "CREATE TABLE \(qTable) (\n" + lines.joined(separator: ",\n") + "\n)"
        let tableComment = draft.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if dialect == .mysql {
            createSQL += " ENGINE=InnoDB DEFAULT CHARSET=utf8mb4"
            if !tableComment.isEmpty {
                createSQL += " COMMENT=\(dialect.literal(tableComment))"
            }
        } else if dialect == .clickhouse {
            let orderCols = pkCols.isEmpty ? [dialect.quoteIdentifier(validCols[0].name.trimmingCharacters(in: .whitespacesAndNewlines))] : pkCols
            createSQL += "\nENGINE = MergeTree()\nORDER BY (\(orderCols.joined(separator: ", ")))"
            if !tableComment.isEmpty {
                createSQL += "\nCOMMENT \(dialect.literal(tableComment))"
            }
        }

        var statements = [createSQL]
        if dialect == .postgres {
            if !tableComment.isEmpty {
                statements.append("COMMENT ON TABLE \(qTable) IS \(dialect.literal(tableComment))")
            }
            for col in validCols {
                let c = col.comment.trimmingCharacters(in: .whitespacesAndNewlines)
                if !c.isEmpty {
                    let qCol = dialect.quoteIdentifier(col.name.trimmingCharacters(in: .whitespacesAndNewlines))
                    statements.append("COMMENT ON COLUMN \(qTable).\(qCol) IS \(dialect.literal(c))")
                }
            }
        }
        return statements
    }

    // MARK: - Columns

    public static func addColumn(_ draft: ColumnDraft, table: TableRef, dialect: SQLDialect) -> [String] {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = draft.dataType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !type.isEmpty else { return [] }

        let qTable = dialect.qualifiedName(table)
        let qCol = dialect.quoteIdentifier(name)
        var statements = ["ALTER TABLE \(qTable) ADD COLUMN \(qCol) \(columnDefinition(draft, dialect: dialect, forceNotNull: false))"]

        let comment = draft.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if dialect == .postgres && !comment.isEmpty {
            statements.append("COMMENT ON COLUMN \(qTable).\(qCol) IS \(dialect.literal(comment))")
        }
        return statements
    }

    public static func alterColumn(from old: ColumnInfo, to new: ColumnDraft, table: TableRef, dialect: SQLDialect) -> [String] {
        let newName = new.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let newType = new.dataType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, !newType.isEmpty else { return [] }

        let qTable = dialect.qualifiedName(table)
        let oldDraft = ColumnDraft.from(old, dialect: dialect)

        switch dialect {
        case .postgres:
            var statements: [String] = []
            if newName != old.name {
                statements.append("ALTER TABLE \(qTable) RENAME COLUMN \(dialect.quoteIdentifier(old.name)) TO \(dialect.quoteIdentifier(newName))")
            }
            let qCol = dialect.quoteIdentifier(newName)
            if newType != old.dataType.trimmingCharacters(in: .whitespacesAndNewlines) {
                statements.append("ALTER TABLE \(qTable) ALTER COLUMN \(qCol) TYPE \(newType)")
            }
            if new.nullable != old.nullable {
                statements.append("ALTER TABLE \(qTable) ALTER COLUMN \(qCol) \(new.nullable ? "DROP NOT NULL" : "SET NOT NULL")")
            }
            let oldDef = oldDraft.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let newDef = new.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if newDef != oldDef {
                if newDef.isEmpty {
                    statements.append("ALTER TABLE \(qTable) ALTER COLUMN \(qCol) DROP DEFAULT")
                } else {
                    statements.append("ALTER TABLE \(qTable) ALTER COLUMN \(qCol) SET DEFAULT \(newDef)")
                }
            }
            let oldComment = old.comment
            let newComment = new.comment
            if newComment != oldComment {
                let expr = newComment.isEmpty ? "NULL" : dialect.literal(newComment)
                statements.append("COMMENT ON COLUMN \(qTable).\(qCol) IS \(expr)")
            }
            return statements

        case .mysql:
            let oldDefNorm = oldDraft.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let newDefNorm = new.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let unchanged = newName == old.name
                && newType == old.dataType.trimmingCharacters(in: .whitespacesAndNewlines)
                && new.nullable == old.nullable
                && newDefNorm == oldDefNorm
                && new.autoIncrement == oldDraft.autoIncrement
                && new.comment == old.comment
            if unchanged { return [] }

            let def = columnDefinition(new, dialect: .mysql, forceNotNull: false)
            if newName != old.name {
                return ["ALTER TABLE \(qTable) CHANGE COLUMN \(dialect.quoteIdentifier(old.name)) \(dialect.quoteIdentifier(newName)) \(def)"]
            }
            return ["ALTER TABLE \(qTable) MODIFY COLUMN \(dialect.quoteIdentifier(newName)) \(def)"]

        case .sqlite:
            if newName != old.name {
                return ["ALTER TABLE \(qTable) RENAME COLUMN \(dialect.quoteIdentifier(old.name)) TO \(dialect.quoteIdentifier(newName))"]
            }
            return []

        case .clickhouse:
            var statements: [String] = []
            if newName != old.name {
                statements.append("ALTER TABLE \(qTable) RENAME COLUMN \(dialect.quoteIdentifier(old.name)) TO \(dialect.quoteIdentifier(newName))")
            }
            let qCol = dialect.quoteIdentifier(newName)
            let oldDef = oldDraft.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let newDef = new.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if newType != old.dataType.trimmingCharacters(in: .whitespacesAndNewlines) || new.nullable != old.nullable || newDef != oldDef {
                let effectiveType = clickhouseType(newType, nullable: new.nullable)
                var stmt = "ALTER TABLE \(qTable) MODIFY COLUMN \(qCol) \(effectiveType)"
                if !newDef.isEmpty { stmt += " DEFAULT \(newDef)" }
                statements.append(stmt)
            }
            if new.comment != old.comment {
                statements.append("ALTER TABLE \(qTable) COMMENT COLUMN \(qCol) \(dialect.literal(new.comment))")
            }
            return statements
        }
    }

    public static func dropColumn(_ columnName: String, table: TableRef, dialect: SQLDialect) -> [String] {
        let name = columnName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return [] }
        return ["ALTER TABLE \(dialect.qualifiedName(table)) DROP COLUMN \(dialect.quoteIdentifier(name))"]
    }

    // MARK: - Indexes

    public static func createIndex(_ draft: IndexDraft, table: TableRef, dialect: SQLDialect) -> [String] {
        let cols = draft.columns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cols.isEmpty else { return [] }
        let rawName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let indexName = rawName.isEmpty ? "idx_\(table.name)_\(cols.joined(separator: "_"))" : rawName
        let unique = draft.isUnique ? "UNIQUE " : ""
        let qTable = dialect.qualifiedName(table)
        let qCols = cols.map { dialect.quoteIdentifier($0) }.joined(separator: ", ")
        let method = draft.method.trimmingCharacters(in: .whitespacesAndNewlines)
        if dialect == .postgres && !method.isEmpty {
            return ["CREATE \(unique)INDEX \(dialect.quoteIdentifier(indexName)) ON \(qTable) USING \(method) (\(qCols))"]
        }
        return ["CREATE \(unique)INDEX \(dialect.quoteIdentifier(indexName)) ON \(qTable) (\(qCols))"]
    }

    public static func dropIndex(_ index: IndexInfo, table: TableRef, dialect: SQLDialect) -> [String] {
        let qTable = dialect.qualifiedName(table)
        let qName = dialect.quoteIdentifier(index.name)
        switch dialect {
        case .postgres:
            if index.isConstraint || index.isPrimary {
                return ["ALTER TABLE \(qTable) DROP CONSTRAINT \(qName)"]
            }
            if let schema = table.schema, !schema.isEmpty {
                return ["DROP INDEX \(dialect.quoteIdentifier(schema)).\(qName)"]
            }
            return ["DROP INDEX \(qName)"]
        case .mysql:
            if index.isPrimary {
                return ["ALTER TABLE \(qTable) DROP PRIMARY KEY"]
            }
            return ["DROP INDEX \(qName) ON \(qTable)"]
        case .sqlite:
            if !table.database.isEmpty && table.database != "main" {
                return ["DROP INDEX \(dialect.quoteIdentifier(table.database)).\(qName)"]
            }
            return ["DROP INDEX \(qName)"]
        case .clickhouse:
            return ["ALTER TABLE \(qTable) DROP INDEX \(qName)"]
        }
    }

    // MARK: - Foreign Keys

    public static func addForeignKey(_ draft: ForeignKeyDraft, table: TableRef, dialect: SQLDialect) -> [String] {
        let cols = draft.columns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let refCols = draft.referencedColumns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let refTableRaw = draft.referencedTable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cols.isEmpty, !refCols.isEmpty, cols.count == refCols.count, !refTableRaw.isEmpty else { return [] }

        let rawName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fkName = rawName.isEmpty ? "fk_\(table.name)_\(cols.joined(separator: "_"))" : rawName

        let qRefTable = qualifyReferenceTable(refTableRaw, relativeTo: table, dialect: dialect)
        let qCols = cols.map { dialect.quoteIdentifier($0) }.joined(separator: ", ")
        let qRefCols = refCols.map { dialect.quoteIdentifier($0) }.joined(separator: ", ")

        var sql = "ALTER TABLE \(dialect.qualifiedName(table)) ADD CONSTRAINT \(dialect.quoteIdentifier(fkName)) FOREIGN KEY (\(qCols)) REFERENCES \(qRefTable) (\(qRefCols))"
        let onUpdate = draft.onUpdate.trimmingCharacters(in: .whitespacesAndNewlines)
        let onDelete = draft.onDelete.trimmingCharacters(in: .whitespacesAndNewlines)
        if !onUpdate.isEmpty && onUpdate != "NO ACTION" { sql += " ON UPDATE \(onUpdate)" }
        if !onDelete.isEmpty && onDelete != "NO ACTION" { sql += " ON DELETE \(onDelete)" }
        return [sql]
    }

    public static func dropForeignKey(_ fk: ForeignKeyInfo, table: TableRef, dialect: SQLDialect) -> [String] {
        let qTable = dialect.qualifiedName(table)
        let qName = dialect.quoteIdentifier(fk.name)
        switch dialect {
        case .postgres: return ["ALTER TABLE \(qTable) DROP CONSTRAINT \(qName)"]
        case .mysql: return ["ALTER TABLE \(qTable) DROP FOREIGN KEY \(qName)"]
        case .sqlite, .clickhouse: return []
        }
    }

    // MARK: - Rename & Schemas

    public static func renameObject(_ table: TableRef, to newName: String, dialect: SQLDialect) -> [String] {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != table.name else { return [] }
        switch dialect {
        case .postgres:
            let kw: String
            switch table.kind {
            case .view: kw = "VIEW"
            case .materializedView: kw = "MATERIALIZED VIEW"
            default: kw = "TABLE"
            }
            return ["ALTER \(kw) \(dialect.qualifiedName(table)) RENAME TO \(dialect.quoteIdentifier(trimmed))"]
        case .mysql, .clickhouse:
            let dest = TableRef(database: table.database, schema: nil, name: trimmed, kind: table.kind)
            return ["RENAME TABLE \(dialect.qualifiedName(table)) TO \(dialect.qualifiedName(dest))"]
        case .sqlite:
            return ["ALTER TABLE \(dialect.qualifiedName(table)) RENAME TO \(dialect.quoteIdentifier(trimmed))"]
        }
    }

    public static func createSchema(_ name: String, dialect: SQLDialect) -> [String] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, dialect == .postgres else { return [] }
        return ["CREATE SCHEMA \(dialect.quoteIdentifier(trimmed))"]
    }

    public static func dropSchema(_ name: String, dialect: SQLDialect) -> [String] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, dialect == .postgres else { return [] }
        return ["DROP SCHEMA \(dialect.quoteIdentifier(trimmed))"]
    }

    // MARK: - Formatting helpers

    private static func qualifyReferenceTable(_ raw: String, relativeTo table: TableRef, dialect: SQLDialect) -> String {
        let parts = raw.split(separator: ".", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
        if parts.count == 2 {
            return "\(dialect.quoteIdentifier(parts[0])).\(dialect.quoteIdentifier(parts[1]))"
        }
        switch dialect {
        case .postgres:
            if let schema = table.schema, !schema.isEmpty {
                return "\(dialect.quoteIdentifier(schema)).\(dialect.quoteIdentifier(raw))"
            }
            return dialect.quoteIdentifier(raw)
        case .mysql, .clickhouse:
            if !table.database.isEmpty {
                return "\(dialect.quoteIdentifier(table.database)).\(dialect.quoteIdentifier(raw))"
            }
            return dialect.quoteIdentifier(raw)
        case .sqlite:
            return dialect.quoteIdentifier(raw)
        }
    }

    private static func clickhouseType(_ rawType: String, nullable: Bool) -> String {
        let t = rawType.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = t.lowercased()
        if nullable {
            if lower.hasPrefix("nullable(") || lower.hasPrefix("array(") || lower.hasPrefix("map(") || lower.hasPrefix("tuple(") {
                return t
            }
            return "Nullable(\(t))"
        } else {
            if lower.hasPrefix("nullable("), t.hasSuffix(")") {
                return String(t.dropFirst("Nullable(".count).dropLast())
            }
            return t
        }
    }

    private static func columnDefinition(_ draft: ColumnDraft, dialect: SQLDialect, forceNotNull: Bool) -> String {
        let type = draft.dataType.trimmingCharacters(in: .whitespacesAndNewlines)
        let isNotNull = forceNotNull || !draft.nullable
        let def = draft.defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = [type]

        switch dialect {
        case .postgres, .sqlite:
            if isNotNull { parts.append("NOT NULL") }
            if !def.isEmpty { parts.append("DEFAULT \(def)") }

        case .mysql:
            parts.append(isNotNull ? "NOT NULL" : "NULL")
            if !def.isEmpty { parts.append("DEFAULT \(def)") }
            let extra = mysqlPreservedExtra(from: draft.extra, autoIncrement: draft.autoIncrement)
            if !extra.isEmpty { parts.append(extra) }
            let comment = draft.comment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !comment.isEmpty { parts.append("COMMENT \(dialect.literal(comment))") }

        case .clickhouse:
            parts = [clickhouseType(type, nullable: !isNotNull)]
            if !def.isEmpty { parts.append("DEFAULT \(def)") }
            let comment = draft.comment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !comment.isEmpty { parts.append("COMMENT \(dialect.literal(comment))") }
        }
        return parts.joined(separator: " ")
    }

    static func mysqlPreservedExtra(from rawExtra: String, autoIncrement: Bool) -> String {
        var cleaned = rawExtra
        for token in ["DEFAULT_GENERATED", "auto_increment", "AUTO_INCREMENT"] {
            cleaned = cleaned.replacingOccurrences(of: token, with: "", options: .caseInsensitive)
        }
        cleaned = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var parts: [String] = []
        if autoIncrement { parts.append("AUTO_INCREMENT") }
        if !cleaned.isEmpty { parts.append(cleaned) }
        return parts.joined(separator: " ")
    }

    /// Converts MySQL's unquoted `information_schema.COLUMNS.COLUMN_DEFAULT` value into a valid SQL DEFAULT expression.
    public static func formatMySQLStoredDefault(_ raw: String?, dataType: String, extra: String) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let upper = trimmed.uppercased()
        if extra.localizedCaseInsensitiveContains("DEFAULT_GENERATED") {
            if upper.hasPrefix("CURRENT_TIMESTAMP") || upper == "NULL" || trimmed.hasPrefix("(") || trimmed.hasPrefix("'") {
                return trimmed
            }
            return "(\(trimmed))"
        }
        if upper == "NULL" || upper.hasPrefix("CURRENT_TIMESTAMP") || trimmed.hasPrefix("'") || trimmed.hasPrefix("b'") || trimmed.hasPrefix("B'") {
            return trimmed
        }
        let baseType = dataType.lowercased().split(whereSeparator: { !$0.isLetter }).first.map(String.init) ?? ""
        let numericBases: Set<String> = ["int", "integer", "tinyint", "smallint", "mediumint", "bigint", "decimal", "numeric", "float", "double", "real", "bit", "year", "bool", "boolean"]
        if numericBases.contains(baseType), Double(trimmed) != nil {
            return trimmed
        }
        return SQLDialect.mysql.literal(raw)
    }
}
