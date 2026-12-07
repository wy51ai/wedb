import BSON
import Foundation

public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case csv
    case tsv
    case json
    case sqlInsert
    case markdown

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .csv: return "CSV"
        case .tsv: return "TSV"
        case .json: return "JSON"
        case .sqlInsert: return "SQL INSERT"
        case .markdown: return "Markdown"
        }
    }

    public var fileExtension: String {
        switch self {
        case .csv: return "csv"
        case .tsv: return "tsv"
        case .json: return "json"
        case .sqlInsert: return "sql"
        case .markdown: return "md"
        }
    }
}

public enum Exporter {
    public static func export(_ format: ExportFormat, columns: [ResultColumn], rows: [[String?]], documents: [String]? = nil,
                              tableName: String = "table_name", dialect: SQLDialect = .postgres, includeHeader: Bool = true) -> String {
        switch format {
        case .csv: return delimited(columns: columns, rows: rows, separator: ",", includeHeader: includeHeader)
        case .tsv: return delimited(columns: columns, rows: rows, separator: "\t", includeHeader: includeHeader)
        case .json:
            if let documents { return mongoJSON(documents) }
            return json(columns: columns, rows: rows)
        case .sqlInsert: return sqlInserts(columns: columns, rows: rows, tableName: tableName, dialect: dialect)
        case .markdown: return markdown(columns: columns, rows: rows)
        }
    }

    public static func delimited(columns: [ResultColumn], rows: [[String?]], separator: Character, includeHeader: Bool = true) -> String {
        func field(_ v: String?) -> String {
            guard let v else { return "" }
            if separator == "\t" {
                return v.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
            }
            if v.contains(separator) || v.contains("\"") || v.contains("\n") || v.contains("\r") || v.hasPrefix(" ") || v.hasSuffix(" ") {
                return "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return v
        }
        var lines: [String] = []
        if includeHeader { lines.append(columns.map { field($0.name) }.joined(separator: String(separator))) }
        for row in rows { lines.append(row.map(field).joined(separator: String(separator))) }
        return lines.joined(separator: separator == "," ? "\r\n" : "\n") + (lines.isEmpty ? "" : (separator == "," ? "\r\n" : "\n"))
    }

    static let numericTypes: Set<String> = [
        "integer", "int", "int2", "int4", "int8", "smallint", "bigint", "tinyint", "mediumint", "real", "float", "float4", "float8",
        "double", "double precision", "numeric", "decimal", "oid", "year", "long",
    ]

    static func isNumericType(_ t: String) -> Bool { numericTypes.contains(t.lowercased()) }

    public static func jsonString(_ s: String) -> String {
        var out = "\""
        for c in s.unicodeScalars {
            switch c {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if c.value < 0x20 { out += String(format: "\\u%04x", c.value) } else { out.unicodeScalars.append(c) }
            }
        }
        return out + "\""
    }

    public static func json(columns: [ResultColumn], rows: [[String?]]) -> String {
        let objects = rows.map { row -> String in
            let fields = columns.enumerated().map { idx, col -> String in
                let v = idx < row.count ? row[idx] : nil
                let value: String
                if let v {
                    let t = col.typeName.lowercased()
                    if isNumericType(t), Double(v) != nil, !v.isEmpty {
                        value = v
                    } else if t == "boolean" || t == "bool", v == "true" || v == "false" {
                        value = v
                    } else if (t == "json" || t == "jsonb"), (try? JSONSerialization.jsonObject(with: Data(v.utf8), options: [.fragmentsAllowed])) != nil {
                        value = v
                    } else {
                        value = jsonString(v)
                    }
                } else {
                    value = "null"
                }
                return "    \(jsonString(col.name)): \(value)"
            }
            return "  {\n" + fields.joined(separator: ",\n") + "\n  }"
        }
        return "[\n" + objects.joined(separator: ",\n") + "\n]\n"
    }

    public static func mongoJSON(_ documents: [String]) -> String {
        let items = documents.map { text -> String in
            guard let doc = try? ShellParser.parseDocument(text) else { return "  " + jsonString(text) }
            return "  " + BSONText.extendedJSON(doc, indent: 1)
        }
        return "[\n" + items.joined(separator: ",\n") + "\n]\n"
    }

    public static func sqlInserts(columns: [ResultColumn], rows: [[String?]], tableName: String, dialect: SQLDialect) -> String {
        let cols = columns.map { dialect.quoteIdentifier($0.name) }.joined(separator: ", ")
        return rows.map { row in
            let values = columns.enumerated().map { idx, col -> String in
                guard idx < row.count, let v = row[idx] else { return "NULL" }
                if isNumericType(col.typeName), Double(v) != nil { return v }
                return dialect.literal(v)
            }.joined(separator: ", ")
            return "INSERT INTO \(tableName) (\(cols)) VALUES (\(values));"
        }.joined(separator: "\n") + (rows.isEmpty ? "" : "\n")
    }

    public static func markdown(columns: [ResultColumn], rows: [[String?]]) -> String {
        func cell(_ v: String?) -> String {
            (v ?? "NULL").replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: "<br>")
        }
        var lines = ["| " + columns.map { cell($0.name) }.joined(separator: " | ") + " |"]
        lines.append("|" + columns.map { _ in " --- " }.joined(separator: "|") + "|")
        for row in rows { lines.append("| " + row.map(cell).joined(separator: " | ") + " |") }
        return lines.joined(separator: "\n") + "\n"
    }
}

extension BSONText {
    /// MongoDB relaxed Extended JSON v2.
    public static func extendedJSON(_ value: Primitive, pretty: Bool = true, indent: Int = 0) -> String {
        let pad = pretty ? String(repeating: "  ", count: indent) : ""
        let padIn = pretty ? String(repeating: "  ", count: indent + 1) : ""
        func wrap(_ key: String, _ inner: String) -> String {
            pretty ? "{ \"\(key)\": \(inner) }" : "{\"\(key)\":\(inner)}"
        }
        switch value {
        case let doc as Document:
            if doc.isArray {
                if doc.values.isEmpty { return "[]" }
                if !pretty {
                    return "[" + doc.values.map { extendedJSON($0, pretty: false) }.joined(separator: ",") + "]"
                }
                return "[\n" + doc.values.map { padIn + extendedJSON($0, pretty: true, indent: indent + 1) }.joined(separator: ",\n") + "\n" + pad + "]"
            }
            if doc.keys.isEmpty { return "{}" }
            if !pretty {
                return "{" + doc.pairs.map { Exporter.jsonString($0.key) + ":" + extendedJSON($0.value, pretty: false) }.joined(separator: ",") + "}"
            }
            return "{\n" + doc.pairs.map { padIn + Exporter.jsonString($0.key) + ": " + extendedJSON($0.value, pretty: true, indent: indent + 1) }.joined(separator: ",\n") + "\n" + pad + "}"
        case let s as String: return Exporter.jsonString(s)
        case let i as Int32: return String(i)
        case let i as Int: return wrap("$numberLong", "\"\(i)\"")
        case let d as Double:
            if d.isNaN { return wrap("$numberDouble", "\"NaN\"") }
            if d.isInfinite { return wrap("$numberDouble", d > 0 ? "\"Infinity\"" : "\"-Infinity\"") }
            return d == d.rounded() && abs(d) < 1e15 ? String(format: "%.1f", d) : "\(d)"
        case let b as Bool: return b ? "true" : "false"
        case let o as ObjectId: return wrap("$oid", "\"\(o.hexString)\"")
        case let date as Date: return wrap("$date", "\"\(isoString(date))\"")
        case is Null: return "null"
        case let dec as Decimal128: return wrap("$numberDecimal", "\"\(decimalString(dec))\"")
        case let bin as Binary:
            let b64 = bin.data.base64EncodedString()
            let sub = String(format: "%02x", binarySubtypeCode(bin.subType))
            return pretty
                ? "{ \"$binary\": { \"base64\": \"\(b64)\", \"subType\": \"\(sub)\" } }"
                : "{\"$binary\":{\"base64\":\"\(b64)\",\"subType\":\"\(sub)\"}}"
        case let r as RegularExpression:
            return pretty
                ? "{ \"$regularExpression\": { \"pattern\": \(Exporter.jsonString(r.pattern)), \"options\": \"\(r.options)\" } }"
                : "{\"$regularExpression\":{\"pattern\":\(Exporter.jsonString(r.pattern)),\"options\":\"\(r.options)\"}}"
        case let t as Timestamp:
            let ts = UInt32(bitPattern: t.timestamp), inc = UInt32(bitPattern: t.increment)
            return pretty
                ? "{ \"$timestamp\": { \"t\": \(ts), \"i\": \(inc) } }"
                : "{\"$timestamp\":{\"t\":\(ts),\"i\":\(inc)}}"
        case is MinKey: return wrap("$minKey", "1")
        case is MaxKey: return wrap("$maxKey", "1")
        case let js as JavaScriptCode: return wrap("$code", Exporter.jsonString(js.code))
        default: return Exporter.jsonString(String(describing: value))
        }
    }
}
