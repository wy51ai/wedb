import Foundation
import NIOCore
import PostgresNIO

/// Renders Postgres binary-format values as display text close to what psql prints.
enum PGValueFormatter {
    private static let pgEpoch: Int64 = 946_684_800

    private static let utcCalendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    static func string(_ cell: PostgresCell) -> String? {
        guard var buffer = cell.bytes else { return nil }
        if cell.format == .text {
            return buffer.readString(length: buffer.readableBytes)
        }
        return format(&buffer, oid: cell.dataType.rawValue)
    }

    static func typeName(_ type: PostgresDataType) -> String {
        type.knownSQLName?.lowercased() ?? "oid \(type.rawValue)"
    }

    static func format(_ buffer: inout ByteBuffer, oid: UInt32) -> String {
        let n = buffer.readableBytes
        switch oid {
        case 16: // bool
            return (buffer.readInteger(as: UInt8.self) ?? 0) != 0 ? "true" : "false"
        case 18: // "char"
            return buffer.readString(length: n) ?? ""
        case 20: return buffer.readInteger(as: Int64.self).map { String($0) } ?? hex(&buffer)
        case 21: return buffer.readInteger(as: Int16.self).map { String($0) } ?? hex(&buffer)
        case 23: return buffer.readInteger(as: Int32.self).map { String($0) } ?? hex(&buffer)
        case 26, 24, 2202, 2203, 2204, 2205, 2206, 3734, 3769, 4089, 4096, 28, 29: // oid & reg* & xid & cid
            return buffer.readInteger(as: UInt32.self).map { String($0) } ?? hex(&buffer)
        case 700:
            return buffer.readInteger(as: UInt32.self).map { formatFloat(Double(Float(bitPattern: $0))) } ?? hex(&buffer)
        case 701:
            return buffer.readInteger(as: UInt64.self).map { formatFloat(Double(bitPattern: $0)) } ?? hex(&buffer)
        case 790: // money
            guard let v = buffer.readInteger(as: Int64.self) else { return hex(&buffer) }
            let sign = v < 0 ? "-" : ""
            let a = v.magnitude
            return "\(sign)$\(a / 100).\(String(format: "%02d", a % 100))"
        case 1700: return formatNumeric(&buffer)
        case 25, 1042, 1043, 19, 705, 142, 114, 3614, 3615, 1033:
            return buffer.readString(length: n) ?? hex(&buffer)
        case 3802: // jsonb
            _ = buffer.readInteger(as: UInt8.self)
            return buffer.readString(length: buffer.readableBytes) ?? ""
        case 4072: // jsonpath
            _ = buffer.readInteger(as: UInt8.self)
            return buffer.readString(length: buffer.readableBytes) ?? ""
        case 2950: // uuid
            guard let bytes = buffer.readBytes(length: 16) else { return hex(&buffer) }
            let h = bytes.map { String(format: "%02x", $0) }.joined()
            let a = Array(h)
            return String(a[0..<8]) + "-" + String(a[8..<12]) + "-" + String(a[12..<16]) + "-" + String(a[16..<20]) + "-" + String(a[20..<32])
        case 17: // bytea
            return "\\x" + (buffer.readBytes(length: n) ?? []).map { String(format: "%02x", $0) }.joined()
        case 1082: // date
            guard let days = buffer.readInteger(as: Int32.self) else { return hex(&buffer) }
            if days == Int32.max { return "infinity" }
            if days == Int32.min { return "-infinity" }
            let d = Date(timeIntervalSince1970: TimeInterval(Int64(days) * 86_400 + pgEpoch))
            let c = utcCalendar.dateComponents([.year, .month, .day], from: d)
            return formatYMD(c)
        case 1114, 1184: // timestamp, timestamptz
            guard let micros = buffer.readInteger(as: Int64.self) else { return hex(&buffer) }
            return formatTimestamp(micros, withZone: oid == 1184)
        case 1083: // time
            guard let micros = buffer.readInteger(as: Int64.self) else { return hex(&buffer) }
            return formatTime(micros)
        case 1266: // timetz
            guard let micros = buffer.readInteger(as: Int64.self), let zone = buffer.readInteger(as: Int32.self) else { return hex(&buffer) }
            return formatTime(micros) + formatOffset(seconds: -Int(zone))
        case 1186: // interval
            guard let micros = buffer.readInteger(as: Int64.self), let days = buffer.readInteger(as: Int32.self), let months = buffer.readInteger(as: Int32.self) else { return hex(&buffer) }
            return formatInterval(micros: micros, days: days, months: months)
        case 869, 650: // inet, cidr
            return formatInet(&buffer, isCidrType: oid == 650) ?? hex(&buffer)
        case 829: // macaddr
            return (buffer.readBytes(length: n) ?? []).map { String(format: "%02x", $0) }.joined(separator: ":")
        case 774: // macaddr8
            return (buffer.readBytes(length: n) ?? []).map { String(format: "%02x", $0) }.joined(separator: ":")
        case 1560, 1562: // bit, varbit
            guard let len = buffer.readInteger(as: Int32.self), let bytes = buffer.readBytes(length: buffer.readableBytes) else { return hex(&buffer) }
            var s = ""
            for i in 0..<Int(len) {
                let byte = bytes[i / 8]
                s.append((byte >> (7 - UInt8(i % 8))) & 1 == 1 ? "1" : "0")
            }
            return s
        case 600: // point
            guard let x = buffer.readInteger(as: UInt64.self), let y = buffer.readInteger(as: UInt64.self) else { return hex(&buffer) }
            return "(\(formatFloat(Double(bitPattern: x))),\(formatFloat(Double(bitPattern: y))))"
        case 3220: // pg_lsn
            guard let v = buffer.readInteger(as: UInt64.self) else { return hex(&buffer) }
            return String(format: "%X/%X", UInt32(v >> 32), UInt32(v & 0xFFFF_FFFF))
        default:
            let saved = buffer
            if let arr = formatArray(&buffer) { return arr }
            buffer = saved
            return textOrHex(&buffer)
        }
    }

    // MARK: - Helpers

    static func hex(_ buffer: inout ByteBuffer) -> String {
        "\\x" + (buffer.readBytes(length: buffer.readableBytes) ?? []).map { String(format: "%02x", $0) }.joined()
    }

    static func textOrHex(_ buffer: inout ByteBuffer) -> String {
        let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
        if let s = String(bytes: bytes, encoding: .utf8),
           !s.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" && $0 != "\t" && $0 != "\r" }) {
            return s
        }
        return "\\x" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func formatFloat(_ d: Double) -> String {
        if d.isNaN { return "NaN" }
        if d.isInfinite { return d > 0 ? "Infinity" : "-Infinity" }
        if d == d.rounded() && abs(d) < 1e15 { return String(Int64(d)) }
        return "\(d)"
    }

    static func formatYMD(_ c: DateComponents) -> String {
        let y = c.year ?? 0
        if y <= 0 { return String(format: "%04d-%02d-%02d BC", 1 - y, c.month ?? 0, c.day ?? 0) }
        return String(format: "%04d-%02d-%02d", y, c.month ?? 0, c.day ?? 0)
    }

    static func fraction(_ us: Int64) -> String {
        guard us != 0 else { return "" }
        var s = String(format: "%06lld", us)
        while s.hasSuffix("0") { s.removeLast() }
        return "." + s
    }

    static func formatOffset(seconds: Int) -> String {
        let sign = seconds < 0 ? "-" : "+"
        let a = abs(seconds)
        let h = a / 3600, m = (a % 3600) / 60
        return m == 0 ? String(format: "%@%02d", sign, h) : String(format: "%@%02d:%02d", sign, h, m)
    }

    static func formatTimestamp(_ micros: Int64, withZone: Bool) -> String {
        if micros == Int64.max { return "infinity" }
        if micros == Int64.min { return "-infinity" }
        var secs = micros / 1_000_000
        var us = micros % 1_000_000
        if us < 0 { us += 1_000_000; secs -= 1 }
        let date = Date(timeIntervalSince1970: TimeInterval(secs + pgEpoch))
        var cal = utcCalendar
        var offset = 0
        if withZone {
            cal.timeZone = TimeZone.current
            offset = TimeZone.current.secondsFromGMT(for: date)
        }
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        var s = formatYMD(c)
        s += String(format: " %02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0) + fraction(us)
        if withZone { s += formatOffset(seconds: offset) }
        return s
    }

    static func formatTime(_ micros: Int64) -> String {
        let total = micros / 1_000_000
        let us = micros % 1_000_000
        return String(format: "%02lld:%02lld:%02lld", total / 3600, (total % 3600) / 60, total % 60) + fraction(us)
    }

    static func formatInterval(micros: Int64, days: Int32, months: Int32) -> String {
        var parts: [String] = []
        let years = months / 12, mons = months % 12
        if years != 0 { parts.append("\(years) year\(abs(years) == 1 ? "" : "s")") }
        if mons != 0 { parts.append("\(mons) mon\(abs(mons) == 1 ? "" : "s")") }
        if days != 0 { parts.append("\(days) day\(abs(days) == 1 ? "" : "s")") }
        if micros != 0 || parts.isEmpty {
            let neg = micros < 0
            let m = micros.magnitude
            let total = m / 1_000_000
            let t = String(format: "%02llu:%02llu:%02llu", total / 3600, (total % 3600) / 60, total % 60) + fraction(Int64(m % 1_000_000))
            parts.append((neg ? "-" : "") + t)
        }
        return parts.joined(separator: " ")
    }

    static func formatNumeric(_ buffer: inout ByteBuffer) -> String {
        guard let ndigits = buffer.readInteger(as: Int16.self),
              let weight = buffer.readInteger(as: Int16.self),
              let sign = buffer.readInteger(as: UInt16.self),
              let dscale = buffer.readInteger(as: Int16.self) else { return hex(&buffer) }
        switch sign {
        case 0xC000: return "NaN"
        case 0xD000: return "Infinity"
        case 0xF000: return "-Infinity"
        default: break
        }
        var digits: [Int16] = []
        for _ in 0..<Int(ndigits) { digits.append(buffer.readInteger(as: Int16.self) ?? 0) }
        func digit(_ i: Int) -> Int16 { i >= 0 && i < digits.count ? digits[i] : 0 }
        var intPart = ""
        if weight < 0 {
            intPart = "0"
        } else {
            for i in 0...Int(weight) {
                let d = digit(i)
                intPart += i == 0 ? String(d) : String(format: "%04d", d)
            }
        }
        var result = (sign == 0x4000 ? "-" : "") + intPart
        if dscale > 0 {
            var frac = ""
            var i = Int(weight) + 1
            while frac.count < Int(dscale) {
                frac += String(format: "%04d", digit(i))
                i += 1
            }
            result += "." + frac.prefix(Int(dscale))
        }
        return result
    }

    static func formatInet(_ buffer: inout ByteBuffer, isCidrType: Bool) -> String? {
        guard let family = buffer.readInteger(as: UInt8.self),
              let bits = buffer.readInteger(as: UInt8.self),
              let _ = buffer.readInteger(as: UInt8.self),
              let nb = buffer.readInteger(as: UInt8.self),
              let addr = buffer.readBytes(length: Int(nb)) else { return nil }
        var text: String
        if family == 2 || nb == 4 {
            text = addr.map(String.init).joined(separator: ".")
            if isCidrType || bits != 32 { text += "/\(bits)" }
        } else {
            var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            var bytes = addr
            _ = bytes.withUnsafeMutableBytes { raw in
                inet_ntop(AF_INET6, raw.baseAddress, &out, socklen_t(INET6_ADDRSTRLEN))
            }
            text = String(cString: out)
            if isCidrType || bits != 128 { text += "/\(bits)" }
        }
        return text
    }

    static func formatArray(_ buffer: inout ByteBuffer) -> String? {
        guard let ndim = buffer.readInteger(as: Int32.self), (0...6).contains(ndim),
              let flags = buffer.readInteger(as: Int32.self), flags == 0 || flags == 1,
              let elemOid = buffer.readInteger(as: UInt32.self), elemOid > 0 else { return nil }
        if ndim == 0 { return buffer.readableBytes == 0 ? "{}" : nil }
        var dims: [Int] = []
        for _ in 0..<ndim {
            guard let size = buffer.readInteger(as: Int32.self), size >= 0, buffer.readInteger(as: Int32.self) != nil else { return nil }
            dims.append(Int(size))
        }
        let total = dims.reduce(1, *)
        guard total <= buffer.readableBytes / 4 + 1 else { return nil }
        var elements: [String?] = []
        elements.reserveCapacity(total)
        for _ in 0..<total {
            guard let len = buffer.readInteger(as: Int32.self) else { return nil }
            if len == -1 { elements.append(nil); continue }
            guard len >= 0, var slice = buffer.readSlice(length: Int(len)) else { return nil }
            elements.append(format(&slice, oid: elemOid))
        }
        guard buffer.readableBytes == 0 else { return nil }
        let isNumeric: Set<UInt32> = [20, 21, 23, 700, 701, 1700, 16, 26]
        func quote(_ v: String?) -> String {
            guard let v else { return "NULL" }
            if isNumeric.contains(elemOid) { return v }
            if v.isEmpty || v.uppercased() == "NULL" || v.contains(where: { "{},\"\\ \t\n".contains($0) }) {
                return "\"" + v.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
            }
            return v
        }
        var index = 0
        func build(_ dim: Int) -> String {
            if dim == dims.count - 1 {
                var parts: [String] = []
                for _ in 0..<dims[dim] { parts.append(quote(elements[index])); index += 1 }
                return "{" + parts.joined(separator: ",") + "}"
            }
            return "{" + (0..<dims[dim]).map { _ in build(dim + 1) }.joined(separator: ",") + "}"
        }
        return build(0)
    }
}
