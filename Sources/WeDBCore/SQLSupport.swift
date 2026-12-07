import Foundation

public enum SQLDialect: Sendable {
    case postgres
    case mysql
    case sqlite
    case clickhouse

    public func quoteIdentifier(_ name: String) -> String {
        switch self {
        case .postgres, .sqlite: return "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        case .mysql, .clickhouse: return "`" + name.replacingOccurrences(of: "`", with: "``") + "`"
        }
    }

    public func literal(_ value: String?) -> String {
        guard let value else { return "NULL" }
        switch self {
        case .postgres, .sqlite:
            return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
        case .mysql, .clickhouse:
            var out = "'"
            for ch in value.unicodeScalars {
                switch ch {
                case "\\": out += "\\\\"
                case "'": out += "\\'"
                case "\0": out += "\\0"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\u{1A}": out += "\\Z"
                default: out.unicodeScalars.append(ch)
                }
            }
            return out + "'"
        }
    }

    public func qualifiedName(_ table: TableRef) -> String {
        switch self {
        case .postgres:
            if let schema = table.schema, !schema.isEmpty {
                return quoteIdentifier(schema) + "." + quoteIdentifier(table.name)
            }
            return quoteIdentifier(table.name)
        case .mysql, .clickhouse:
            if !table.database.isEmpty {
                return quoteIdentifier(table.database) + "." + quoteIdentifier(table.name)
            }
            return quoteIdentifier(table.name)
        case .sqlite:
            if !table.database.isEmpty && table.database != "main" {
                return quoteIdentifier(table.database) + "." + quoteIdentifier(table.name)
            }
            return quoteIdentifier(table.name)
        }
    }

    public func selectPage(_ table: TableRef, page: PageRequest) -> String {
        var sql = "SELECT * FROM \(qualifiedName(table))"
        let filter = page.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty { sql += " WHERE \(filter)" }
        if !page.sort.isEmpty {
            sql += " ORDER BY " + page.sort.map { quoteIdentifier($0.column) + ($0.ascending ? " ASC" : " DESC") }.joined(separator: ", ")
        }
        sql += " LIMIT \(page.limit) OFFSET \(page.offset)"
        return sql
    }

    public func countQuery(_ table: TableRef, filter: String) -> String {
        var sql = "SELECT COUNT(*) FROM \(qualifiedName(table))"
        let filter = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty { sql += " WHERE \(filter)" }
        return sql
    }
}

/// A pending edit in the data grid of a SQL table.
public enum RowChange: Hashable, Sendable {
    /// `key` maps primary-key columns to their original values.
    case update(key: [String: String?], values: [String: String?])
    case insert(values: [String: String?])
    case delete(key: [String: String?])
}

public enum SQLChangeBuilder {
    public static func statements(for changes: [RowChange], table: TableRef, columnOrder: [String], dialect: SQLDialect) -> [String] {
        let name = dialect.qualifiedName(table)
        func ordered(_ dict: [String: String?]) -> [(String, String?)] {
            dict.sorted { (columnOrder.firstIndex(of: $0.key) ?? Int.max, $0.key) < (columnOrder.firstIndex(of: $1.key) ?? Int.max, $1.key) }
        }
        func whereClause(_ key: [String: String?]) -> String {
            ordered(key).map { col, val in
                val == nil ? "\(dialect.quoteIdentifier(col)) IS NULL" : "\(dialect.quoteIdentifier(col)) = \(dialect.literal(val))"
            }.joined(separator: " AND ")
        }
        return changes.map { change in
            switch change {
            case let .update(key, values):
                let sets = ordered(values).map { "\(dialect.quoteIdentifier($0.0)) = \(dialect.literal($0.1))" }.joined(separator: ", ")
                if dialect == .clickhouse {
                    return "ALTER TABLE \(name) UPDATE \(sets) WHERE \(whereClause(key))"
                }
                return "UPDATE \(name) SET \(sets) WHERE \(whereClause(key))"
            case let .insert(values):
                let pairs = ordered(values)
                if pairs.isEmpty {
                    return (dialect == .postgres || dialect == .sqlite) ? "INSERT INTO \(name) DEFAULT VALUES" : "INSERT INTO \(name) () VALUES ()"
                }
                let cols = pairs.map { dialect.quoteIdentifier($0.0) }.joined(separator: ", ")
                let vals = pairs.map { dialect.literal($0.1) }.joined(separator: ", ")
                return "INSERT INTO \(name) (\(cols)) VALUES (\(vals))"
            case let .delete(key):
                if dialect == .clickhouse {
                    return "ALTER TABLE \(name) DELETE WHERE \(whereClause(key))"
                }
                return "DELETE FROM \(name) WHERE \(whereClause(key))"
            }
        }
    }
}

public enum SQLSplitter {
    /// Splits a script into statements, respecting quotes, comments, dollar-quoting (Postgres) and DELIMITER (MySQL).
    public static func split(_ script: String, dialect: SQLDialect) -> [String] {
        let chars = Array(script)
        var statements: [String] = []
        var current = ""
        var i = 0
        var delimiter = ";"
        var atLineStart = true

        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !isOnlyComments(trimmed) { statements.append(trimmed) }
            current = ""
        }

        while i < chars.count {
            let c = chars[i]

            if dialect == .mysql && atLineStart {
                // DELIMITER command occupies a whole line.
                var j = i
                while j < chars.count, chars[j] == " " || chars[j] == "\t" { j += 1 }
                let rest = String(chars[j..<min(chars.count, j + 10)])
                if rest.uppercased().hasPrefix("DELIMITER ") || rest.uppercased() == "DELIMITER" {
                    var end = j
                    while end < chars.count, chars[end] != "\n" { end += 1 }
                    let line = String(chars[j..<end]).trimmingCharacters(in: .whitespaces)
                    let newDelim = line.dropFirst("DELIMITER".count).trimmingCharacters(in: .whitespaces)
                    flush()
                    if !newDelim.isEmpty { delimiter = newDelim }
                    i = end
                    continue
                }
            }
            atLineStart = (c == "\n")

            // Comments
            if c == "-" && i + 1 < chars.count && chars[i + 1] == "-" {
                while i < chars.count && chars[i] != "\n" { current.append(chars[i]); i += 1 }
                continue
            }
            if c == "#" && (dialect == .mysql || dialect == .clickhouse) {
                while i < chars.count && chars[i] != "\n" { current.append(chars[i]); i += 1 }
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                current.append("/*"); i += 2
                while i < chars.count && !(chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "/") { current.append(chars[i]); i += 1 }
                if i < chars.count { current.append("*/"); i += 2 }
                continue
            }
            // Quotes
            if c == "'" || c == "\"" || (c == "`" && dialect != .postgres) {
                current.append(c); i += 1
                while i < chars.count {
                    let d = chars[i]
                    current.append(d); i += 1
                    if d == "\\" && (dialect == .mysql || dialect == .clickhouse) && c != "`" && i < chars.count {
                        current.append(chars[i]); i += 1
                        continue
                    }
                    if d == c {
                        if i < chars.count && chars[i] == c { current.append(chars[i]); i += 1; continue }
                        break
                    }
                }
                continue
            }
            // Dollar quoting
            if c == "$" && dialect == .postgres {
                var j = i + 1
                while j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" { j += 1 }
                if j < chars.count && chars[j] == "$" && !(i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber || chars[i - 1] == "_")) {
                    let tag = String(chars[i...j])
                    if tag.dropFirst().dropLast().first?.isNumber != true {
                        current += tag
                        i = j + 1
                        let tagChars = Array(tag)
                        while i < chars.count {
                            if chars[i] == "$" && i + tagChars.count <= chars.count && Array(chars[i..<i + tagChars.count]) == tagChars {
                                current += tag
                                i += tagChars.count
                                break
                            }
                            current.append(chars[i]); i += 1
                        }
                        continue
                    }
                }
            }
            // Delimiter
            let delimChars = Array(delimiter)
            if c == delimChars[0] && i + delimChars.count <= chars.count && Array(chars[i..<i + delimChars.count]) == delimChars {
                flush()
                i += delimChars.count
                continue
            }
            current.append(c)
            i += 1
        }
        flush()
        return statements
    }

    static func isOnlyComments(_ sql: String) -> Bool {
        var s = sql[...]
        while !s.isEmpty {
            s = s.drop(while: { $0.isWhitespace })
            if s.hasPrefix("--") || s.hasPrefix("#") {
                s = s.drop(while: { $0 != "\n" })
            } else if s.hasPrefix("/*") {
                if let r = s.range(of: "*/") { s = s[r.upperBound...] } else { return true }
            } else {
                return s.isEmpty
            }
        }
        return true
    }

    /// Returns the statement surrounding `location` (a UTF-16 offset), with its range.
    public static func statement(at location: Int, in script: String, dialect: SQLDialect) -> String? {
        let ns = script as NSString
        let parts = split(script, dialect: dialect)
        var searchFrom = 0
        var best: String?
        for part in parts {
            let r = ns.range(of: part, options: [], range: NSRange(location: searchFrom, length: ns.length - searchFrom))
            guard r.location != NSNotFound else { continue }
            if location <= r.location + r.length + 1 { return part }
            best = part
            searchFrom = r.location + r.length
        }
        return best
    }

    /// The first keyword of a statement, uppercased, skipping comments.
    public static func leadingKeyword(_ sql: String) -> String {
        var s = sql[...]
        while true {
            s = s.drop(while: { $0.isWhitespace || $0 == "(" })
            if s.hasPrefix("--") || s.hasPrefix("#") {
                s = s.drop(while: { $0 != "\n" })
            } else if s.hasPrefix("/*") {
                guard let r = s.range(of: "*/") else { return "" }
                s = s[r.upperBound...]
            } else { break }
        }
        return String(s.prefix(while: { $0.isLetter })).uppercased()
    }
}
