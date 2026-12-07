import Foundation
import NIOCore

public enum RESPValue: Equatable, Sendable {
    case simpleString(String)
    case error(String)
    case integer(Int64)
    case bulkString(Data)
    case null
    case array([RESPValue])
    case boolean(Bool)
    case double(Double)
    case map([Entry])

    public struct Entry: Equatable, Sendable {
        public var key: RESPValue
        public var value: RESPValue
        public init(key: RESPValue, value: RESPValue) {
            self.key = key
            self.value = value
        }
    }

    public var stringValue: String? {
        switch self {
        case .simpleString(let s), .error(let s): return s
        case .integer(let i): return String(i)
        case .double(let d): return "\(d)"
        case .boolean(let b): return b ? "true" : "false"
        case .bulkString(let d):
            if let s = String(data: d, encoding: .utf8) { return s }
            return "0x" + d.map { String(format: "%02X", $0) }.joined()
        case .null, .array, .map: return nil
        }
    }

    public var intValue: Int64? {
        switch self {
        case .integer(let i): return i
        case .simpleString(let s): return Int64(s)
        case .bulkString(let d): return String(data: d, encoding: .utf8).flatMap(Int64.init)
        default: return nil
        }
    }

    public var arrayValue: [RESPValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }

    public var displayString: String {
        switch self {
        case .null: return "(nil)"
        case .simpleString(let s), .error(let s): return s
        case .integer(let i): return String(i)
        case .double(let d): return "\(d)"
        case .boolean(let b): return b ? "true" : "false"
        case .bulkString(let d):
            if let s = String(data: d, encoding: .utf8) { return s }
            return "0x" + d.map { String(format: "%02X", $0) }.joined()
        case .array(let items):
            return "[" + items.map(\.displayString).joined(separator: ", ") + "]"
        case .map(let entries):
            return "{" + entries.map { "\($0.key.displayString): \($0.value.displayString)" }.joined(separator: ", ") + "}"
        }
    }
}

public enum RESPCodec {
    public static func encodeCommand(_ args: [String], into buffer: inout ByteBuffer) {
        buffer.writeString("*\(args.count)\r\n")
        for arg in args {
            let bytes = Array(arg.utf8)
            buffer.writeString("$\(bytes.count)\r\n")
            buffer.writeBytes(bytes)
            buffer.writeString("\r\n")
        }
    }

    /// Attempts to decode one complete RESP2/RESP3 frame. Returns `nil` (restoring `readerIndex`) if more bytes are needed.
    public static func decode(from buffer: inout ByteBuffer) throws -> RESPValue? {
        let savedIndex = buffer.readerIndex
        do {
            guard let value = try decodeFrame(from: &buffer) else {
                buffer.moveReaderIndex(to: savedIndex)
                return nil
            }
            return value
        } catch {
            buffer.moveReaderIndex(to: savedIndex)
            throw error
        }
    }

    private static func readLine(from buffer: inout ByteBuffer) -> String? {
        let start = buffer.readerIndex
        let readable = buffer.readableBytes
        guard readable >= 2 else { return nil }
        for offset in 0..<(readable - 1) {
            if buffer.getInteger(at: start + offset, as: UInt8.self) == 13,
               buffer.getInteger(at: start + offset + 1, as: UInt8.self) == 10 {
                let s = buffer.readString(length: offset) ?? ""
                buffer.moveReaderIndex(forwardBy: 2)
                return s
            }
        }
        return nil
    }

    private static func decodeFrame(from buffer: inout ByteBuffer) throws -> RESPValue? {
        guard let prefix = buffer.readInteger(as: UInt8.self) else { return nil }
        switch prefix {
        case UInt8(ascii: "+"):
            guard let line = readLine(from: &buffer) else { return nil }
            return .simpleString(line)

        case UInt8(ascii: "-"):
            guard let line = readLine(from: &buffer) else { return nil }
            return .error(line)

        case UInt8(ascii: ":"):
            guard let line = readLine(from: &buffer) else { return nil }
            guard let n = Int64(line) else { throw DatabaseError("Invalid RESP integer: \(line)") }
            return .integer(n)

        case UInt8(ascii: "$"), UInt8(ascii: "="):
            guard let line = readLine(from: &buffer) else { return nil }
            guard let len = Int(line) else { throw DatabaseError("Invalid RESP bulk length: \(line)") }
            if len < 0 { return .null }
            guard buffer.readableBytes >= len + 2 else { return nil }
            let bytes = buffer.readBytes(length: len) ?? []
            buffer.moveReaderIndex(forwardBy: 2)
            if prefix == UInt8(ascii: "="), bytes.count >= 4, bytes[3] == UInt8(ascii: ":") {
                return .bulkString(Data(bytes.dropFirst(4)))
            }
            return .bulkString(Data(bytes))

        case UInt8(ascii: "*"), UInt8(ascii: "~"), UInt8(ascii: ">"):
            guard let line = readLine(from: &buffer) else { return nil }
            guard let count = Int(line) else { throw DatabaseError("Invalid RESP array length: \(line)") }
            if count < 0 { return .null }
            var items: [RESPValue] = []
            items.reserveCapacity(min(count, 1024))
            for _ in 0..<count {
                guard let item = try decodeFrame(from: &buffer) else { return nil }
                items.append(item)
            }
            return .array(items)

        case UInt8(ascii: "%"):
            guard let line = readLine(from: &buffer) else { return nil }
            guard let count = Int(line) else { throw DatabaseError("Invalid RESP map length: \(line)") }
            if count < 0 { return .null }
            var entries: [RESPValue.Entry] = []
            entries.reserveCapacity(min(count, 512))
            for _ in 0..<count {
                guard let k = try decodeFrame(from: &buffer),
                      let v = try decodeFrame(from: &buffer) else { return nil }
                entries.append(RESPValue.Entry(key: k, value: v))
            }
            return .map(entries)

        case UInt8(ascii: "_"):
            guard readLine(from: &buffer) != nil else { return nil }
            return .null

        case UInt8(ascii: "#"):
            guard let line = readLine(from: &buffer) else { return nil }
            return .boolean(line == "t")

        case UInt8(ascii: ","):
            guard let line = readLine(from: &buffer) else { return nil }
            if line == "inf" { return .double(.infinity) }
            if line == "-inf" { return .double(-.infinity) }
            if line == "nan" { return .double(.nan) }
            guard let d = Double(line) else { throw DatabaseError("Invalid RESP double: \(line)") }
            return .double(d)

        case UInt8(ascii: "("):
            guard let line = readLine(from: &buffer) else { return nil }
            return .simpleString(line)

        case UInt8(ascii: "!"):
            guard let line = readLine(from: &buffer), let len = Int(line) else { return nil }
            guard buffer.readableBytes >= len + 2 else { return nil }
            let msg = buffer.readString(length: len) ?? ""
            buffer.moveReaderIndex(forwardBy: 2)
            return .error(msg)

        default:
            throw DatabaseError("Unexpected RESP prefix byte: \(prefix)")
        }
    }
}

public enum RedisCommandParser {
    /// Parses a multi-line Redis command script into `(args, source)` pairs.
    public static func parseScript(_ text: String) throws -> [(args: [String], source: String)] {
        var out: [(args: [String], source: String)] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            let args = try tokenize(line)
            if !args.isEmpty {
                out.append((args, line))
            }
        }
        return out
    }

    public static func tokenize(_ line: String) throws -> [String] {
        let chars = Array(line)
        var args: [String] = []
        var i = 0
        while i < chars.count {
            while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 }
            if i >= chars.count { break }
            if chars[i] == "#" { break }
            let c = chars[i]
            if c == "\"" || c == "'" {
                let quote = c
                i += 1
                var token = ""
                var closed = false
                while i < chars.count {
                    let d = chars[i]
                    i += 1
                    if d == quote { closed = true; break }
                    if d == "\\" && quote == "\"" && i < chars.count {
                        let e = chars[i]
                        i += 1
                        switch e {
                        case "n": token.append("\n")
                        case "r": token.append("\r")
                        case "t": token.append("\t")
                        case "\"": token.append("\"")
                        case "\\": token.append("\\")
                        default: token.append(e)
                        }
                    } else {
                        token.append(d)
                    }
                }
                if !closed { throw DatabaseError(L("Unterminated string")) }
                args.append(token)
            } else {
                var token = ""
                while i < chars.count && chars[i] != " " && chars[i] != "\t" {
                    token.append(chars[i])
                    i += 1
                }
                args.append(token)
            }
        }
        return args
    }

    private static let readOnlySimpleCommands: Set<String> = [
        "PING", "ECHO", "INFO", "DBSIZE", "TIME", "TYPE", "TTL", "PTTL", "EXISTS", "KEYS", "SCAN",
        "GET", "MGET", "STRLEN", "GETRANGE", "SUBSTR", "GETBIT", "BITCOUNT", "BITPOS",
        "HGET", "HMGET", "HGETALL", "HKEYS", "HVALS", "HLEN", "HEXISTS", "HSCAN", "HRANDFIELD",
        "LLEN", "LRANGE", "LINDEX", "LPOS",
        "SMEMBERS", "SCARD", "SISMEMBER", "SMISMEMBER", "SRANDMEMBER", "SSCAN", "SINTER", "SUNION", "SDIFF",
        "ZRANGE", "ZREVRANGE", "ZRANGEBYSCORE", "ZREVRANGEBYSCORE", "ZRANGEBYLEX", "ZSCORE", "ZMSCORE",
        "ZCARD", "ZCOUNT", "ZLEXCOUNT", "ZRANK", "ZREVRANK", "ZSCAN", "ZRANDMEMBER",
        "XLEN", "XRANGE", "XREVRANGE", "XREAD",
        "PFCOUNT", "GEOPOS", "GEODIST", "GEOHASH", "GEOSEARCH",
        "SELECT", "ROLE", "COMMAND", "RANDOMKEY", "DUMP", "TOUCH",
    ]

    public static func isReadOnlyCommand(_ args: [String]) -> Bool {
        guard let first = args.first?.uppercased() else { return true }
        if readOnlySimpleCommands.contains(first) { return true }
        let sub = args.count > 1 ? args[1].uppercased() : ""
        switch first {
        case "CLIENT": return ["LIST", "INFO", "ID", "GETNAME", "NO-EVICT", "TRACKINGINFO"].contains(sub)
        case "CONFIG": return sub == "GET"
        case "OBJECT": return ["ENCODING", "FREQ", "IDLETIME", "REFCOUNT", "HELP"].contains(sub)
        case "MEMORY": return ["USAGE", "STATS", "DOCTOR", "MALLOC-STATS"].contains(sub)
        case "CLUSTER": return ["INFO", "NODES", "SLOTS", "SHARDS", "KEYSLOT", "MYID"].contains(sub)
        case "ACL": return ["LIST", "USERS", "GETUSER", "WHOAMI", "CAT", "LOG"].contains(sub)
        case "SLOWLOG": return ["GET", "LEN"].contains(sub)
        case "XINFO": return ["STREAM", "GROUPS", "CONSUMERS"].contains(sub)
        case "LATENCY": return ["LATEST", "HISTORY", "GRAPH", "DOCTOR"].contains(sub)
        default: return false
        }
    }

    public static func quoteArg(_ s: String) -> String {
        if !s.isEmpty && !s.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "\\" || $0 == "#" }) {
            return s
        }
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }
}
