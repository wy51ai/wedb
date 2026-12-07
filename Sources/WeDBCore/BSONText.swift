import BSON
import Foundation
import NIOCore

/// Converts BSON values to mongosh-style text and back.
public enum BSONText {
    // MARK: Formatting

    public static func format(_ value: Primitive, pretty: Bool = true, indent: Int = 0) -> String {
        let pad = String(repeating: "  ", count: indent)
        let padIn = String(repeating: "  ", count: indent + 1)
        switch value {
        case let doc as Document:
            if doc.isArray {
                let items = doc.values
                if items.isEmpty { return "[]" }
                if !pretty || items.allSatisfy(isScalar) && items.count <= 8 {
                    return "[" + items.map { format($0, pretty: false) }.joined(separator: ", ") + "]"
                }
                return "[\n" + items.map { padIn + format($0, pretty: true, indent: indent + 1) }.joined(separator: ",\n") + "\n" + pad + "]"
            }
            if doc.keys.isEmpty { return "{}" }
            if !pretty {
                return "{ " + doc.pairs.map { formatKey($0.key) + ": " + format($0.value, pretty: false) }.joined(separator: ", ") + " }"
            }
            return "{\n" + doc.pairs.map { padIn + formatKey($0.key) + ": " + format($0.value, pretty: true, indent: indent + 1) }.joined(separator: ",\n") + "\n" + pad + "}"
        case let s as String: return quote(s)
        case let i as Int32: return String(i)
        case let i as Int: return "NumberLong(\(i))"
        case let d as Double: return formatDouble(d)
        case let b as Bool: return b ? "true" : "false"
        case let o as ObjectId: return "ObjectId(\"\(o.hexString)\")"
        case let date as Date: return "ISODate(\"\(isoString(date))\")"
        case is Null: return "null"
        case let dec as Decimal128: return "NumberDecimal(\"\(decimalString(dec))\")"
        case let bin as Binary:
            if case .uuid = bin.subType, bin.count == 16 {
                let h = bin.data.map { String(format: "%02x", $0) }.joined()
                let a = Array(h)
                return "UUID(\"\(String(a[0..<8]))-\(String(a[8..<12]))-\(String(a[12..<16]))-\(String(a[16..<20]))-\(String(a[20..<32]))\")"
            }
            return "BinData(\(binarySubtypeCode(bin.subType)), \"\(bin.data.base64EncodedString())\")"
        case let r as RegularExpression: return "/\(r.pattern.replacingOccurrences(of: "/", with: "\\/"))/\(r.options)"
        case let t as Timestamp: return "Timestamp(\(UInt32(bitPattern: t.timestamp)), \(UInt32(bitPattern: t.increment)))"
        case is MinKey: return "MinKey()"
        case is MaxKey: return "MaxKey()"
        case let js as JavaScriptCode: return "Code(\(quote(js.code)))"
        case let js as JavaScriptCodeWithScope: return "Code(\(quote(js.code)), \(format(js.scope, pretty: false)))"
        default: return quote(String(describing: value))
        }
    }

    /// Short text for a grid cell.
    public static func cell(_ value: Primitive) -> String {
        switch value {
        case let s as String: return s
        case let o as ObjectId: return o.hexString
        case let date as Date: return isoString(date)
        case let i as Int: return String(i)
        case let d as Double: return formatDouble(d)
        case let dec as Decimal128: return decimalString(dec)
        case let doc as Document: return format(doc, pretty: false)
        default: return format(value, pretty: false)
        }
    }

    public static func typeName(_ value: Primitive) -> String {
        switch value {
        case let doc as Document: return doc.isArray ? "array" : "object"
        case is String: return "string"
        case is Int32: return "int"
        case is Int: return "long"
        case is Double: return "double"
        case is Bool: return "bool"
        case is ObjectId: return "objectId"
        case is Date: return "date"
        case is Null: return "null"
        case is Decimal128: return "decimal"
        case is Binary: return "binData"
        case is RegularExpression: return "regex"
        case is Timestamp: return "timestamp"
        case is MinKey: return "minKey"
        case is MaxKey: return "maxKey"
        default: return "javascript"
        }
    }

    static func isScalar(_ v: Primitive) -> Bool { !(v is Document) }

    static func binarySubtypeCode(_ s: Binary.SubType) -> Int {
        switch s {
        case .generic: return 0
        case .function: return 1
        case .uuid: return 4
        case .md5: return 5
        case .userDefined(let v): return Int(v)
        }
    }

    static func formatKey(_ key: String) -> String {
        let isIdent = !key.isEmpty && key.unicodeScalars.enumerated().allSatisfy { i, c in
            (c == "_" || c == "$" || (c.properties.isAlphabetic && c.isASCII) || (i > 0 && c.properties.numericType != nil && c.isASCII))
        }
        return isIdent ? key : quote(key)
    }

    public static func quote(_ s: String) -> String {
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

    static func formatDouble(_ d: Double) -> String {
        if d.isNaN { return "NaN" }
        if d.isInfinite { return d > 0 ? "Infinity" : "-Infinity" }
        if d == d.rounded() && abs(d) < 1e15 { return String(format: "%.1f", d) }
        return "\(d)"
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func isoString(_ date: Date) -> String { isoFormatter.string(from: date) }

    static func parseDate(_ s: String) -> Date? {
        if let d = isoFormatter.date(from: s) { return d }
        let f = ISO8601DateFormatter()
        for opts: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withFullDate], [.withFullDate, .withTime, .withColonSeparatorInTime], [.withFullDate, .withTime, .withColonSeparatorInTime, .withFractionalSeconds]] {
            f.formatOptions = opts
            if let d = f.date(from: s) { return d }
        }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "UTC")
        for fmt in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd"] {
            df.dateFormat = fmt
            if let d = df.date(from: s) { return d }
        }
        return nil
    }

    // MARK: Decimal128

    static func decimalParts(_ d: Decimal128) -> (high: UInt64, low: UInt64) {
        let doc: Document = ["v": d]
        var buf = doc.makeByteBuffer()
        buf.moveReaderIndex(forwardBy: 7)
        let low = buf.readInteger(endianness: .little, as: UInt64.self) ?? 0
        let high = buf.readInteger(endianness: .little, as: UInt64.self) ?? 0
        return (high, low)
    }

    static func makeDecimal(high: UInt64, low: UInt64) -> Decimal128? {
        var buf = ByteBufferAllocator().buffer(capacity: 32)
        buf.writeInteger(Int32(4 + 1 + 2 + 16 + 1), endianness: .little)
        buf.writeInteger(UInt8(0x13))
        buf.writeBytes([UInt8(ascii: "v"), 0])
        buf.writeInteger(low, endianness: .little)
        buf.writeInteger(high, endianness: .little)
        buf.writeInteger(UInt8(0))
        return Document(buffer: buf)["v"] as? Decimal128
    }

    public static func decimalString(_ d: Decimal128) -> String {
        let (high, low) = decimalParts(d)
        let negative = high >> 63 == 1
        let comb = (high >> 58) & 0x1F
        if comb == 0x1F { return "NaN" }
        if comb == 0x1E { return negative ? "-Infinity" : "Infinity" }
        var exponent: Int
        var coHigh: UInt64
        if (high >> 61) & 0x3 == 0x3 {
            // Non-canonical large coefficient: value is zero.
            exponent = Int((high >> 47) & 0x3FFF) - 6176
            coHigh = 0
            return (negative ? "-" : "") + "0" + (exponent < 0 ? "E\(exponent)" : "")
        } else {
            exponent = Int((high >> 49) & 0x3FFF) - 6176
            coHigh = high & 0x1_FFFF_FFFF_FFFF
        }
        // 128-bit coefficient to decimal digits.
        var hi = coHigh, lo = low
        var digits = ""
        if hi == 0 && lo == 0 { digits = "0" }
        while hi != 0 || lo != 0 {
            let qh = hi / 10
            let rh = hi % 10
            let (ql, rl) = (10 as UInt64).dividingFullWidth((rh, lo))
            hi = qh
            lo = ql
            digits = String(rl) + digits
        }
        let adjusted = exponent + digits.count - 1
        var s: String
        if exponent <= 0 && adjusted >= -6 {
            if exponent == 0 {
                s = digits
            } else {
                let pointPos = digits.count + exponent
                if pointPos > 0 {
                    s = String(digits.prefix(pointPos)) + "." + String(digits.dropFirst(pointPos))
                } else {
                    s = "0." + String(repeating: "0", count: -pointPos) + digits
                }
            }
        } else {
            s = String(digits.prefix(1))
            if digits.count > 1 { s += "." + digits.dropFirst() }
            s += "E" + (adjusted >= 0 ? "+" : "") + String(adjusted)
        }
        return (negative ? "-" : "") + s
    }

    public static func parseDecimal(_ text: String) -> Decimal128? {
        var s = text.trimmingCharacters(in: .whitespaces)
        var negative = false
        if s.hasPrefix("-") { negative = true; s.removeFirst() } else if s.hasPrefix("+") { s.removeFirst() }
        let lower = s.lowercased()
        if lower == "nan" { return makeDecimal(high: 0x7C00_0000_0000_0000, low: 0) }
        if lower == "inf" || lower == "infinity" { return makeDecimal(high: (negative ? 1 << 63 : 0) | 0x7800_0000_0000_0000, low: 0) }
        var exponent = 0
        if let eIdx = s.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            guard let e = Int(s[s.index(after: eIdx)...]) else { return nil }
            exponent = e
            s = String(s[..<eIdx])
        }
        var digits = s
        if let dot = s.firstIndex(of: ".") {
            let frac = s[s.index(after: dot)...]
            exponent -= frac.count
            digits = String(s[..<dot]) + frac
        }
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return nil }
        while digits.count > 1 && digits.hasPrefix("0") { digits.removeFirst() }
        guard digits.count <= 34 else { return nil }
        var hi: UInt64 = 0, lo: UInt64 = 0
        for ch in digits {
            let d = UInt64(ch.wholeNumberValue!)
            let m = lo.multipliedFullWidth(by: 10)
            let hiMul = hi &* 10 &+ m.high
            let (newLo, carry) = m.low.addingReportingOverflow(d)
            lo = newLo
            hi = hiMul &+ (carry ? 1 : 0)
        }
        let biased = exponent + 6176
        guard biased >= 0 && biased <= 0x3FFF else { return nil }
        let high = (negative ? UInt64(1) << 63 : 0) | (UInt64(biased) << 49) | hi
        return makeDecimal(high: high, low: lo)
    }
}
