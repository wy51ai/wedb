import BSON
import Foundation
import NIOCore

public struct ShellParseError: LocalizedError, Sendable {
    public var message: String
    public var offset: Int
    public var errorDescription: String? { L("Syntax error at position {0}: {1}", offset + 1, message) }
}

/// One mongosh-style statement.
public enum MongoShellStatement {
    case showDatabases
    case showCollections
    case use(String)
    case dbMethod(name: String, args: [Primitive])
    case collection(name: String, method: String, args: [Primitive], chain: [(name: String, args: [Primitive])])
}

/// Parser for the subset of JavaScript used in mongosh: values, extended JSON and `db.coll.method()` chains.
public struct ShellParser {
    let chars: [Character]
    var i = 0

    public init(_ text: String) {
        chars = Array(text)
    }

    // MARK: Public entry points

    public static func parseValue(_ text: String) throws -> Primitive {
        var p = ShellParser(text)
        p.skip()
        let v = try p.value()
        p.skip()
        if p.i < p.chars.count { throw p.error(L("Unexpected trailing input")) }
        return v
    }

    /// Parses a document; empty input yields an empty document.
    public static func parseDocument(_ text: String) throws -> Document {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return Document() }
        guard let doc = try parseValue(trimmed) as? Document, !doc.isArray else {
            throw ShellParseError(message: L("Expected a document like { field: value }"), offset: 0)
        }
        return doc
    }

    public static func parseScript(_ text: String) throws -> [(statement: MongoShellStatement, source: String)] {
        var p = ShellParser(text)
        var out: [(MongoShellStatement, String)] = []
        while true {
            p.skip(semicolons: true)
            if p.i >= p.chars.count { break }
            let start = p.i
            let st = try p.statement()
            out.append((st, String(p.chars[start..<p.i]).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return out
    }

    // MARK: Statements

    mutating func statement() throws -> MongoShellStatement {
        let word = identifier()
        switch word {
        case "show":
            skipInline()
            let what = identifier()
            switch what {
            case "dbs", "databases": return .showDatabases
            case "collections", "tables": return .showCollections
            default: throw error(L("Unsupported: show {0}", what))
            }
        case "use":
            skipInline()
            let name = identifierOrPath()
            if name.isEmpty { throw error(L("Expected a database name")) }
            return .use(name)
        case "db":
            break
        case "":
            throw error(L("Expected a statement such as db.collection.find()"))
        default:
            throw error(L("Unknown statement '{0}'", word))
        }
        // db.<...>
        var parts: [String] = []
        var collectionName: String?
        while true {
            skip()
            if peek() == "." {
                i += 1
                skip()
                let id = identifier()
                if id.isEmpty { throw error(L("Expected a name after '.'")) }
                skip()
                if peek() == "(" {
                    let args = try arguments()
                    if collectionName == nil && parts.isEmpty {
                        if id == "getCollection" {
                            guard let name = args.first as? String else { throw error(L("getCollection expects a name")) }
                            collectionName = name
                            continue
                        }
                        return .dbMethod(name: id, args: args)
                    }
                    let coll = collectionName ?? parts.joined(separator: ".")
                    var chain: [(String, [Primitive])] = []
                    while true {
                        skip()
                        guard peek() == "." else { break }
                        i += 1
                        skip()
                        let name = identifier()
                        skip()
                        guard peek() == "(" else { throw error(L("Expected '(' after .{0}", name)) }
                        chain.append((name, try arguments()))
                    }
                    return .collection(name: coll, method: id, args: args, chain: chain)
                }
                parts.append(id)
            } else if peek() == "[" {
                i += 1
                skip()
                guard let q = peek(), q == "\"" || q == "'" else { throw error(L("Expected a quoted collection name")) }
                collectionName = try string()
                skip()
                try expect("]")
            } else {
                throw error(L("Expected a method call like db.collection.find()"))
            }
        }
    }

    mutating func arguments() throws -> [Primitive] {
        try expect("(")
        var args: [Primitive] = []
        skip()
        if peek() == ")" { i += 1; return args }
        while true {
            skip()
            args.append(try value())
            skip()
            if peek() == "," { i += 1; skip(); if peek() == ")" { i += 1; return args }; continue }
            try expect(")")
            return args
        }
    }

    // MARK: Values

    mutating func value() throws -> Primitive {
        skip()
        guard let c = peek() else { throw error(L("Unexpected end of input")) }
        switch c {
        case "{": return try object()
        case "[": return try array()
        case "\"", "'", "`": return try string()
        case "/": return try regex()
        case "-", "+", ".", "0"..."9":
            if c == "-" || c == "+" {
                let save = i
                i += 1
                skip()
                if identifierAhead() == "Infinity" {
                    _ = identifier()
                    return c == "-" ? -Double.infinity : Double.infinity
                }
                i = save
            }
            return try number()
        default:
            let save = i
            let id = identifier()
            if id.isEmpty { throw error(L("Unexpected character '{0}'", c)) }
            switch id {
            case "true": return true
            case "false": return false
            case "null", "undefined": return Null()
            case "NaN": return Double.nan
            case "Infinity": return Double.infinity
            case "new":
                skip()
                return try value()
            default:
                skip()
                guard peek() == "(" else {
                    i = save
                    throw error(L("Unknown identifier '{0}'", id))
                }
                let args = try arguments()
                return try constructor(id, args)
            }
        }
    }

    mutating func constructor(_ name: String, _ args: [Primitive]) throws -> Primitive {
        func str(_ idx: Int = 0) -> String? {
            guard idx < args.count else { return nil }
            switch args[idx] {
            case let s as String: return s
            case let n as Int32: return String(n)
            case let n as Int: return String(n)
            case let d as Double: return d == d.rounded() ? String(Int64(d)) : String(d)
            default: return nil
            }
        }
        switch name {
        case "ObjectId", "ObjectID":
            guard let hex = str() else { return ObjectId() }
            guard let oid = ObjectId(hex) else { throw error(L("Invalid ObjectId \"{0}\"", hex)) }
            return oid
        case "ISODate", "Date":
            if args.isEmpty { return Date() }
            if let s = args.first as? String {
                guard let d = BSONText.parseDate(s) else { throw error(L("Invalid date \"{0}\"", s)) }
                return d
            }
            if let ms = number(args.first) { return Date(timeIntervalSince1970: ms / 1000) }
            throw error(L("Invalid date"))
        case "NumberLong", "Long":
            guard let s = str(), let v = Int(s) else { throw error(L("Invalid NumberLong")) }
            return v
        case "NumberInt", "Int32":
            guard let s = str(), let v = Int32(s) else { throw error(L("Invalid NumberInt")) }
            return v
        case "Double":
            guard let v = number(args.first) else { throw error(L("Invalid Double")) }
            return v
        case "NumberDecimal", "Decimal128":
            guard let s = str(), let d = BSONText.parseDecimal(s) else { throw error(L("Invalid decimal")) }
            return d
        case "Timestamp":
            if args.count == 2, let t = number(args[0]), let inc = number(args[1]) {
                return Timestamp(increment: Int32(bitPattern: UInt32(inc)), timestamp: Int32(bitPattern: UInt32(t)))
            }
            if let doc = args.first as? Document, let t = number(doc["t"]), let inc = number(doc["i"]) {
                return Timestamp(increment: Int32(bitPattern: UInt32(inc)), timestamp: Int32(bitPattern: UInt32(t)))
            }
            throw error(L("Invalid Timestamp"))
        case "UUID":
            let hex = (str() ?? UUID().uuidString).replacingOccurrences(of: "-", with: "")
            guard hex.count == 32, let bytes = hexBytes(hex) else { throw error(L("Invalid UUID")) }
            return binary(bytes, subType: .uuid)
        case "BinData":
            guard args.count == 2, let sub = number(args[0]), let b64 = args[1] as? String, let data = Data(base64Encoded: b64) else { throw error(L("Invalid BinData")) }
            return binary([UInt8](data), subType: subType(Int(sub)))
        case "HexData":
            guard args.count == 2, let sub = number(args[0]), let hex = args[1] as? String, let bytes = hexBytes(hex) else { throw error(L("Invalid HexData")) }
            return binary(bytes, subType: subType(Int(sub)))
        case "MinKey": return MinKey()
        case "MaxKey": return MaxKey()
        case "RegExp":
            guard let p = args.first as? String else { throw error(L("Invalid RegExp")) }
            return RegularExpression(pattern: p, options: (args.count > 1 ? args[1] as? String : nil) ?? "")
        case "Code":
            guard let c = args.first as? String else { throw error(L("Invalid Code")) }
            return JavaScriptCode(c)
        default:
            throw error(L("Unknown function {0}()", name))
        }
    }

    func subType(_ n: Int) -> Binary.SubType {
        switch n {
        case 0: return .generic
        case 1: return .function
        case 4: return .uuid
        case 5: return .md5
        default: return .userDefined(UInt8(truncatingIfNeeded: n))
        }
    }

    func binary(_ bytes: [UInt8], subType: Binary.SubType) -> Binary {
        var buf = ByteBufferAllocator().buffer(capacity: bytes.count)
        buf.writeBytes(bytes)
        return Binary(subType: subType, buffer: buf)
    }

    func hexBytes(_ hex: String) -> [UInt8]? {
        let a = Array(hex)
        guard a.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        var k = 0
        while k < a.count {
            guard let b = UInt8(String(a[k...k + 1]), radix: 16) else { return nil }
            out.append(b)
            k += 2
        }
        return out
    }

    func number(_ p: Primitive?) -> Double? {
        switch p {
        case let v as Int32: return Double(v)
        case let v as Int: return Double(v)
        case let v as Double: return v
        case let s as String: return Double(s)
        default: return nil
        }
    }

    mutating func object() throws -> Primitive {
        try expect("{")
        var doc = Document()
        while true {
            skip()
            if peek() == "}" { i += 1; break }
            let key: String
            guard let c = peek() else { throw error(L("Unterminated object")) }
            if c == "\"" || c == "'" || c == "`" {
                key = try string()
            } else if c.isNumber {
                key = String(describing: try number())
            } else {
                key = identifier()
                if key.isEmpty { throw error(L("Expected a field name")) }
            }
            skip()
            try expect(":")
            let v = try value()
            doc[key] = v
            skip()
            if peek() == "," { i += 1; continue }
            skip()
            try expect("}")
            break
        }
        return extendedJSON(doc)
    }

    func extendedJSON(_ doc: Document) -> Primitive {
        let keys = doc.keys
        guard let first = keys.first, first.hasPrefix("$") else { return doc }
        if keys.count == 1 {
            let v = doc[first]
            switch first {
            case "$oid": if let s = v as? String, let o = ObjectId(s) { return o }
            case "$date":
                if let s = v as? String, let d = BSONText.parseDate(s) { return d }
                if let n = number(v) { return Date(timeIntervalSince1970: n / 1000) }
                if let inner = v as? Document, let s = inner["$numberLong"] as? String, let n = Double(s) { return Date(timeIntervalSince1970: n / 1000) }
            case "$numberLong": if let s = v as? String, let n = Int(s) { return n }
            case "$numberInt": if let s = v as? String, let n = Int32(s) { return n }
            case "$numberDouble": if let s = v as? String, let n = Double(s) { return n }
            case "$numberDecimal": if let s = v as? String, let d = BSONText.parseDecimal(s) { return d }
            case "$regularExpression":
                if let d = v as? Document, let p = d["pattern"] as? String { return RegularExpression(pattern: p, options: d["options"] as? String ?? "") }
            case "$timestamp":
                if let d = v as? Document, let t = number(d["t"]), let inc = number(d["i"]) {
                    return Timestamp(increment: Int32(bitPattern: UInt32(inc)), timestamp: Int32(bitPattern: UInt32(t)))
                }
            case "$binary":
                if let d = v as? Document, let b64 = d["base64"] as? String, let data = Data(base64Encoded: b64) {
                    let st = Int((d["subType"] as? String).flatMap { Int($0, radix: 16) } ?? 0)
                    return binary([UInt8](data), subType: subType(st))
                }
            case "$minKey": return MinKey()
            case "$maxKey": return MaxKey()
            case "$undefined": return Null()
            default: break
            }
        } else if keys.count == 2, first == "$regex", let p = doc["$regex"] as? String, let o = doc["$options"] as? String {
            return RegularExpression(pattern: p, options: o)
        }
        return doc
    }

    mutating func array() throws -> Primitive {
        try expect("[")
        var doc = Document(isArray: true)
        while true {
            skip()
            if peek() == "]" { i += 1; break }
            doc.append(try value())
            skip()
            if peek() == "," { i += 1; continue }
            try expect("]")
            break
        }
        return doc
    }

    mutating func string() throws -> String {
        let q = chars[i]
        i += 1
        var out = ""
        while i < chars.count {
            let c = chars[i]
            i += 1
            if c == q { return out }
            if c == "\\" {
                guard i < chars.count else { break }
                let e = chars[i]
                i += 1
                switch e {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "r": out.append("\r")
                case "b": out.append("\u{8}")
                case "f": out.append("\u{c}")
                case "0": out.append("\0")
                case "u":
                    var hex = ""
                    if i < chars.count && chars[i] == "{" {
                        i += 1
                        while i < chars.count && chars[i] != "}" { hex.append(chars[i]); i += 1 }
                        i += 1
                    } else {
                        for _ in 0..<4 where i < chars.count { hex.append(chars[i]); i += 1 }
                    }
                    guard let v = UInt32(hex, radix: 16) else { throw error(L("Invalid \\u escape")) }
                    if (0xD800...0xDBFF).contains(v), i + 5 < chars.count, chars[i] == "\\", chars[i + 1] == "u",
                       let low = UInt32(String(chars[(i + 2)...(i + 5)]), radix: 16), (0xDC00...0xDFFF).contains(low) {
                        i += 6
                        let combined = 0x10000 + ((v - 0xD800) << 10) + (low - 0xDC00)
                        if let s = Unicode.Scalar(combined) { out.unicodeScalars.append(s) }
                    } else if let s = Unicode.Scalar(v) {
                        out.unicodeScalars.append(s)
                    }
                case "\n": break
                default: out.append(e)
                }
            } else {
                out.append(c)
            }
        }
        throw error(L("Unterminated string"))
    }

    mutating func number() throws -> Primitive {
        let start = i
        if peek() == "-" || peek() == "+" { i += 1 }
        if peek() == "0", i + 1 < chars.count, chars[i + 1] == "x" || chars[i + 1] == "X" {
            i += 2
            let hs = i
            while i < chars.count, chars[i].isHexDigit { i += 1 }
            guard let v = Int(String(chars[hs..<i]), radix: 16) else { throw error(L("Invalid hex number")) }
            let neg = chars[start] == "-"
            return intPrimitive(neg ? -v : v)
        }
        var isFloat = false
        while i < chars.count {
            let c = chars[i]
            if c.isNumber || c == "_" { i += 1 }
            else if c == "." { isFloat = true; i += 1 }
            else if c == "e" || c == "E" {
                isFloat = true
                i += 1
                if peek() == "-" || peek() == "+" { i += 1 }
            } else { break }
        }
        let text = String(chars[start..<i]).replacingOccurrences(of: "_", with: "")
        if !isFloat, let v = Int(text) { return intPrimitive(v) }
        guard let d = Double(text) else { throw error(L("Invalid number '{0}'", text)) }
        return d
    }

    func intPrimitive(_ v: Int) -> Primitive {
        if let small = Int32(exactly: v) { return small }
        return v
    }

    mutating func regex() throws -> Primitive {
        i += 1
        var pattern = ""
        var inClass = false
        while i < chars.count {
            let c = chars[i]
            i += 1
            if c == "\\" && i < chars.count {
                if chars[i] == "/" { pattern.append("/") } else { pattern.append(c); pattern.append(chars[i]) }
                i += 1
                continue
            }
            if c == "[" { inClass = true }
            if c == "]" { inClass = false }
            if c == "/" && !inClass {
                var opts = ""
                while i < chars.count, chars[i].isLetter { opts.append(chars[i]); i += 1 }
                return RegularExpression(pattern: pattern, options: String(opts.sorted()))
            }
            pattern.append(c)
        }
        throw error(L("Unterminated regular expression"))
    }

    // MARK: Lexing helpers

    func peek() -> Character? { i < chars.count ? chars[i] : nil }

    mutating func expect(_ c: Character) throws {
        skip()
        guard peek() == c else {
            throw error(peek().map { L("Expected '{0}' but found '{1}'", c, $0) } ?? L("Expected '{0}' but reached end of input", c))
        }
        i += 1
    }

    func identifierAhead() -> String {
        var j = i
        var s = ""
        while j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" || chars[j] == "$" { s.append(chars[j]); j += 1 }
        return s
    }

    mutating func identifier() -> String {
        var s = ""
        while i < chars.count {
            let c = chars[i]
            if c.isLetter || c == "_" || c == "$" || (c.isNumber && !s.isEmpty) {
                s.append(c)
                i += 1
            } else {
                break
            }
        }
        return s
    }

    mutating func identifierOrPath() -> String {
        var s = ""
        while i < chars.count, !chars[i].isWhitespace, chars[i] != ";" { s.append(chars[i]); i += 1 }
        return s
    }

    mutating func skipInline() {
        while i < chars.count, chars[i] == " " || chars[i] == "\t" { i += 1 }
    }

    mutating func skip(semicolons: Bool = false) {
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace || (semicolons && c == ";") {
                i += 1
            } else if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
            } else if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(chars.count, i + 2)
            } else {
                break
            }
        }
    }

    func error(_ message: String) -> ShellParseError {
        ShellParseError(message: message, offset: i)
    }
}
