import Foundation
import NIOCore
import NIOPosix
import NIOSSL

private final class RESPByteDecoder: ByteToMessageDecoder, @unchecked Sendable {
    typealias InboundOut = RESPValue

    func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        if let value = try RESPCodec.decode(from: &buffer) {
            context.fireChannelRead(wrapInboundOut(value))
            return .continue
        }
        return .needMoreData
    }
}

private final class RESPClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = RESPValue
    private var pending: [EventLoopPromise<RESPValue>] = []

    func enqueue(_ promise: EventLoopPromise<RESPValue>) {
        pending.append(promise)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let value = unwrapInboundIn(data)
        if !pending.isEmpty {
            pending.removeFirst().succeed(value)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        failAll(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        failAll(DatabaseError(L("Disconnected")))
        context.fireChannelInactive()
    }

    private func failAll(_ error: Error) {
        let all = pending
        pending.removeAll()
        for p in all { p.fail(error) }
    }
}

public final class RedisDriver: DatabaseDriver, @unchecked Sendable {
    public let config: ConnectionConfig

    private let lock = AsyncLock()
    private let stateLock = NSLock()
    private var channel: Channel?
    private var handler: RESPClientHandler?
    private var currentDBIndex: Int = 0

    public init(config: ConnectionConfig) {
        self.config = config
        self.currentDBIndex = Self.parseDBIndex(config.database) ?? 0
    }

    public static func parseDBIndex(_ db: String?) -> Int? {
        guard let db, !db.isEmpty else { return nil }
        let clean = db.lowercased().hasPrefix("db") ? String(db.dropFirst(2)) : db
        return Int(clean)
    }

    private func requireWritable() throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
    }

    private func openChannel() async throws -> (Channel, RESPClientHandler) {
        let group = MultiThreadedEventLoopGroup.singleton
        let handler = RESPClientHandler()
        let host = config.host
        let sslMode = config.sslMode
        let timeoutSec = max(1, config.connectTimeout)

        let port = config.port
        let ch = try await withTimeout(seconds: timeoutSec + 1) {
            let bootstrap = ClientBootstrap(group: group)
                .connectTimeout(.seconds(Int64(timeoutSec)))
                .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .channelInitializer { channel in
                    do {
                        var handlers: [ChannelHandler] = []
                        if sslMode != .disable {
                            var tls = TLSConfiguration.makeClientConfiguration()
                            if sslMode != .verifyFull { tls.certificateVerification = .none }
                            let ctx = try NIOSSLContext(configuration: tls)
                            let sni = sslMode == .verifyFull ? host : nil
                            handlers.append(try NIOSSLClientHandler(context: ctx, serverHostname: sni))
                        }
                        handlers.append(ByteToMessageHandler(RESPByteDecoder()))
                        handlers.append(handler)
                        return channel.pipeline.addHandlers(handlers)
                    } catch {
                        return channel.eventLoop.makeFailedFuture(error)
                    }
                }
            return try await bootstrap.connect(host: host, port: port).get()
        }

        if !config.password.isEmpty {
            let authArgs = config.username.isEmpty ? ["AUTH", config.password] : ["AUTH", config.username, config.password]
            let r = try await sendOn(ch, handler: handler, args: authArgs)
            if case .error(let msg) = r {
                try? await ch.close().get()
                throw DatabaseError(msg)
            }
        }
        let defaultIdx = Self.parseDBIndex(config.database) ?? 0
        if defaultIdx > 0 {
            let r = try await sendOn(ch, handler: handler, args: ["SELECT", String(defaultIdx)])
            if case .error(let msg) = r {
                try? await ch.close().get()
                throw DatabaseError(msg)
            }
        }
        _ = try? await sendOn(ch, handler: handler, args: ["CLIENT", "SETNAME", "WeDB"])
        stateLock.withLock {
            self.channel = ch
            self.handler = handler
            self.currentDBIndex = defaultIdx
        }
        return (ch, handler)
    }

    private func sendOn(_ ch: Channel, handler: RESPClientHandler, args: [String]) async throws -> RESPValue {
        let promise = ch.eventLoop.makePromise(of: RESPValue.self)
        var buf = ch.allocator.buffer(capacity: 128)
        RESPCodec.encodeCommand(args, into: &buf)
        let payload = buf
        ch.eventLoop.execute {
            handler.enqueue(promise)
            ch.writeAndFlush(payload, promise: nil)
        }
        return try await promise.futureResult.get()
    }

    private func ensureConnected() async throws -> (Channel, RESPClientHandler) {
        if let pair = stateLock.withLock({ () -> (Channel, RESPClientHandler)? in
            guard let ch = channel, let h = handler, ch.isActive else { return nil }
            return (ch, h)
        }) {
            return pair
        }
        return try await openChannel()
    }

    @discardableResult
    public func send(_ args: [String], database: String? = nil) async throws -> RESPValue {
        try await lock.withLock {
            let (ch, h) = try await self.ensureConnected()
            if let idx = Self.parseDBIndex(database), idx != self.stateLock.withLock({ self.currentDBIndex }) {
                let sel = try await self.sendOn(ch, handler: h, args: ["SELECT", String(idx)])
                if case .error(let msg) = sel { throw DatabaseError(msg) }
                self.stateLock.withLock { self.currentDBIndex = idx }
            }
            let reply = try await self.sendOn(ch, handler: h, args: args)
            if case .error(let msg) = reply { throw DatabaseError(msg) }
            return reply
        }
    }

    public func connect() async throws {
        _ = try await send(["PING"])
    }

    public func disconnect() async {
        let ch = stateLock.withLock { () -> Channel? in
            let cur = channel
            channel = nil
            handler = nil
            return cur
        }
        try? await ch?.close().get()
    }

    public func cancelRunningQuery() async {}

    // MARK: - Metadata

    public func serverVersion() async throws -> String {
        let info = try await send(["INFO", "server"]).stringValue ?? ""
        for line in info.components(separatedBy: .newlines) {
            if line.hasPrefix("valkey_version:") {
                return "Valkey " + line.dropFirst("valkey_version:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if line.hasPrefix("redis_version:") {
                return "Redis " + line.dropFirst("redis_version:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return "Redis"
    }

    public func databases() async throws -> [String] {
        var count = 16
        if let arr = try? await send(["CONFIG", "GET", "databases"]).arrayValue,
           arr.count >= 2,
           let n = arr[1].stringValue.flatMap(Int.init), n > 0 {
            count = min(n, 64)
        }
        if let configured = Self.parseDBIndex(config.database), configured >= count {
            count = configured + 1
        }
        return (0..<count).map { "db\($0)" }
    }

    public func schemas(in database: String) async throws -> [String] { [] }

    public func objects(in database: String, schema: String?) async throws -> [DBObject] {
        let limit = 2000
        var cursor = "0"
        var keys: [String] = []
        var seen = Set<String>()
        repeat {
            let reply = try await send(["SCAN", cursor, "COUNT", "500"], database: database)
            guard let pair = reply.arrayValue, pair.count == 2 else { break }
            cursor = pair[0].stringValue ?? "0"
            if let batch = pair[1].arrayValue {
                for item in batch {
                    if let k = item.stringValue, seen.insert(k).inserted {
                        keys.append(k)
                        if keys.count >= limit { break }
                    }
                }
            }
        } while cursor != "0" && keys.count < limit

        keys.sort()
        var objects: [DBObject] = []
        objects.reserveCapacity(keys.count)
        for key in keys {
            let t = (try? await send(["TYPE", key], database: database).stringValue) ?? ""
            objects.append(DBObject(name: key, kind: .key, comment: t.isEmpty ? nil : t))
        }
        return objects
    }

    public func keyType(_ table: TableRef) async throws -> String {
        (try await send(["TYPE", table.name], database: table.database).stringValue) ?? "none"
    }

    public func structure(of table: TableRef) async throws -> TableStructure {
        let type = try await keyType(table)
        let ttl = (try? await send(["TTL", table.name], database: table.database).intValue) ?? -2
        let encoding = (try? await send(["OBJECT", "ENCODING", table.name], database: table.database).stringValue) ?? ""
        let mem = (try? await send(["MEMORY", "USAGE", table.name], database: table.database).intValue)
        let size = (try? await keyLength(table, type: type)) ?? 0

        let ttlText: String
        switch ttl {
        case -2: ttlText = "expired / missing"
        case -1: ttlText = "no expiry"
        default: ttlText = "\(ttl)s"
        }

        var cols = [
            ColumnInfo(name: "key", dataType: "string", nullable: false, defaultValue: table.name, isPrimaryKey: true),
            ColumnInfo(name: "type", dataType: type, nullable: false, defaultValue: type),
            ColumnInfo(name: "ttl", dataType: "integer", nullable: false, defaultValue: ttlText),
            ColumnInfo(name: "length", dataType: "integer", nullable: false, defaultValue: String(size)),
        ]
        if !encoding.isEmpty {
            cols.append(ColumnInfo(name: "encoding", dataType: "string", nullable: true, defaultValue: encoding))
        }
        if let mem {
            cols.append(ColumnInfo(name: "memory_bytes", dataType: "integer", nullable: true, defaultValue: String(mem)))
        }

        let ddl = await buildKeyDDL(table, type: type, ttl: ttl)
        return TableStructure(columns: cols, indexes: [], foreignKeys: [], ddl: ddl)
    }

    private func buildKeyDDL(_ table: TableRef, type: String, ttl: Int64) async -> String {
        let qk = RedisCommandParser.quoteArg(table.name)
        var lines: [String] = []
        switch type {
        case "string":
            let v = (try? await send(["GET", table.name], database: table.database).stringValue) ?? ""
            lines.append("SET \(qk) \(RedisCommandParser.quoteArg(v))")
        case "hash":
            if let arr = try? await send(["HGETALL", table.name], database: table.database).arrayValue, !arr.isEmpty {
                var parts = ["HSET", qk]
                for item in arr { parts.append(RedisCommandParser.quoteArg(item.stringValue ?? "")) }
                lines.append(parts.joined(separator: " "))
            }
        case "list":
            if let arr = try? await send(["LRANGE", table.name, "0", "99"], database: table.database).arrayValue, !arr.isEmpty {
                let vals = arr.map { RedisCommandParser.quoteArg($0.stringValue ?? "") }.joined(separator: " ")
                lines.append("RPUSH \(qk) \(vals)")
            }
        case "set":
            if let arr = try? await send(["SMEMBERS", table.name], database: table.database).arrayValue, !arr.isEmpty {
                let vals = arr.prefix(100).map { RedisCommandParser.quoteArg($0.stringValue ?? "") }.joined(separator: " ")
                lines.append("SADD \(qk) \(vals)")
            }
        case "zset":
            if let arr = try? await send(["ZRANGE", table.name, "0", "99", "WITHSCORES"], database: table.database).arrayValue, arr.count >= 2 {
                var parts = ["ZADD", qk]
                var i = 0
                while i + 1 < arr.count {
                    parts.append(arr[i + 1].stringValue ?? "0")
                    parts.append(RedisCommandParser.quoteArg(arr[i].stringValue ?? ""))
                    i += 2
                }
                lines.append(parts.joined(separator: " "))
            }
        default:
            lines.append("# \(type) \(qk)")
        }
        if ttl > 0 {
            lines.append("EXPIRE \(qk) \(ttl)")
        }
        return lines.joined(separator: "\n")
    }

    private func keyLength(_ table: TableRef, type: String) async throws -> Int {
        switch type {
        case "string": return 1
        case "hash": return Int((try await send(["HLEN", table.name], database: table.database).intValue) ?? 0)
        case "list": return Int((try await send(["LLEN", table.name], database: table.database).intValue) ?? 0)
        case "set": return Int((try await send(["SCARD", table.name], database: table.database).intValue) ?? 0)
        case "zset": return Int((try await send(["ZCARD", table.name], database: table.database).intValue) ?? 0)
        case "stream": return Int((try await send(["XLEN", table.name], database: table.database).intValue) ?? 0)
        default: return 0
        }
    }

    // MARK: - Data

    public func fetch(_ table: TableRef, page: PageRequest) async throws -> QueryResult {
        let (result, elapsed) = try await measure {
            let type = try await self.keyType(table)
            let filter = page.filter.trimmingCharacters(in: .whitespacesAndNewlines)
            func matches(_ row: [String?]) -> Bool {
                guard !filter.isEmpty else { return true }
                return row.contains { ($0 ?? "").localizedCaseInsensitiveContains(filter) }
            }

            switch type {
            case "string":
                let val = try await self.send(["GET", table.name], database: table.database).stringValue
                let ttl = try await self.send(["TTL", table.name], database: table.database).intValue ?? -1
                let cols = [
                    ResultColumn(name: "key", typeName: "string"),
                    ResultColumn(name: "value", typeName: "string"),
                    ResultColumn(name: "ttl", typeName: "int"),
                ]
                let all: [[String?]] = [[table.name, val, String(ttl)]].filter(matches)
                return QueryResult(statement: "GET \(RedisCommandParser.quoteArg(table.name))", columns: cols, rows: all)

            case "hash":
                let arr = try await self.send(["HGETALL", table.name], database: table.database).arrayValue ?? []
                var rows: [[String?]] = []
                var i = 0
                while i + 1 < arr.count {
                    let row: [String?] = [arr[i].stringValue, arr[i + 1].stringValue]
                    if matches(row) { rows.append(row) }
                    i += 2
                }
                let sliced = Self.slice(rows, page: page)
                return QueryResult(
                    statement: "HGETALL \(RedisCommandParser.quoteArg(table.name))",
                    columns: [ResultColumn(name: "field", typeName: "string"), ResultColumn(name: "value", typeName: "string")],
                    rows: sliced
                )

            case "list":
                let end = filter.isEmpty ? (page.offset + page.limit - 1) : 9999
                let start = filter.isEmpty ? page.offset : 0
                let arr = try await self.send(["LRANGE", table.name, String(start), String(end)], database: table.database).arrayValue ?? []
                var rows: [[String?]] = arr.enumerated().map { idx, item in
                    [String(start + idx), item.stringValue]
                }
                if !filter.isEmpty {
                    rows = Self.slice(rows.filter(matches), page: page)
                }
                return QueryResult(
                    statement: "LRANGE \(RedisCommandParser.quoteArg(table.name)) \(start) \(end)",
                    columns: [ResultColumn(name: "index", typeName: "int"), ResultColumn(name: "value", typeName: "string")],
                    rows: rows
                )

            case "set":
                let arr = try await self.send(["SMEMBERS", table.name], database: table.database).arrayValue ?? []
                let rows = arr.map { [$0.stringValue] }.filter(matches)
                return QueryResult(
                    statement: "SMEMBERS \(RedisCommandParser.quoteArg(table.name))",
                    columns: [ResultColumn(name: "member", typeName: "string")],
                    rows: Self.slice(rows, page: page)
                )

            case "zset":
                let end = filter.isEmpty ? (page.offset + page.limit - 1) : 9999
                let start = filter.isEmpty ? page.offset : 0
                let arr = try await self.send(["ZRANGE", table.name, String(start), String(end), "WITHSCORES"], database: table.database).arrayValue ?? []
                var rows: [[String?]] = []
                var i = 0
                while i + 1 < arr.count {
                    let row: [String?] = [arr[i].stringValue, arr[i + 1].stringValue]
                    if matches(row) { rows.append(row) }
                    i += 2
                }
                if !filter.isEmpty { rows = Self.slice(rows, page: page) }
                return QueryResult(
                    statement: "ZRANGE \(RedisCommandParser.quoteArg(table.name)) \(start) \(end) WITHSCORES",
                    columns: [ResultColumn(name: "member", typeName: "string"), ResultColumn(name: "score", typeName: "double")],
                    rows: rows
                )

            case "stream":
                let arr = try await self.send(["XRANGE", table.name, "-", "+", "COUNT", String(page.offset + page.limit)], database: table.database).arrayValue ?? []
                var rows: [[String?]] = []
                for entry in arr {
                    guard let parts = entry.arrayValue, parts.count >= 2 else { continue }
                    let id = parts[0].stringValue
                    var dict: [String: String] = [:]
                    if let fields = parts[1].arrayValue {
                        var k = 0
                        while k + 1 < fields.count {
                            dict[fields[k].stringValue ?? ""] = fields[k + 1].stringValue ?? ""
                            k += 2
                        }
                    }
                    let json = (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes]))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                    let row: [String?] = [id, json]
                    if matches(row) { rows.append(row) }
                }
                return QueryResult(
                    statement: "XRANGE \(RedisCommandParser.quoteArg(table.name)) - +",
                    columns: [ResultColumn(name: "id", typeName: "string"), ResultColumn(name: "fields", typeName: "json")],
                    rows: Self.slice(rows, page: page)
                )

            default:
                return QueryResult(
                    statement: "TYPE \(RedisCommandParser.quoteArg(table.name))",
                    columns: [ResultColumn(name: "key", typeName: "string"), ResultColumn(name: "type", typeName: "string")],
                    rows: [[table.name, type]]
                )
            }
        }
        var out = result
        out.duration = elapsed
        return out
    }

    private static func slice(_ rows: [[String?]], page: PageRequest) -> [[String?]] {
        guard page.offset < rows.count else { return [] }
        let end = min(rows.count, page.offset + page.limit)
        return Array(rows[page.offset..<end])
    }

    public func count(_ table: TableRef, filter: String) async throws -> Int {
        let type = try await keyType(table)
        return try await keyLength(table, type: type)
    }

    // MARK: - Key mutations

    public func createKey(database: String, key: String, type: String, value: String, field: String = "", score: Double = 0, ttl: Int? = nil) async throws {
        try requireWritable()
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { throw DatabaseError(L("Key name cannot be empty")) }
        switch type {
        case "string":
            _ = try await send(["SET", k, value], database: database)
        case "hash":
            let f = field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "field" : field
            _ = try await send(["HSET", k, f, value], database: database)
        case "list":
            _ = try await send(["RPUSH", k, value], database: database)
        case "set":
            _ = try await send(["SADD", k, value], database: database)
        case "zset":
            _ = try await send(["ZADD", k, "\(score)", value], database: database)
        default:
            _ = try await send(["SET", k, value], database: database)
        }
        if let ttl, ttl > 0 {
            _ = try await send(["EXPIRE", k, String(ttl)], database: database)
        }
    }

    public func updateCell(_ table: TableRef, row: [String?], columnName: String, newValue: String?) async throws {
        try requireWritable()
        let type = try await keyType(table)
        let val = newValue ?? ""
        switch type {
        case "string":
            if columnName == "value" {
                _ = try await send(["SET", table.name, val], database: table.database)
            } else if columnName == "ttl" {
                if let sec = Int(val), sec > 0 {
                    _ = try await send(["EXPIRE", table.name, String(sec)], database: table.database)
                } else {
                    _ = try await send(["PERSIST", table.name], database: table.database)
                }
            }
        case "hash":
            guard let field = row.first ?? nil else { return }
            if columnName == "value" {
                _ = try await send(["HSET", table.name, field, val], database: table.database)
            } else if columnName == "field", val != field, !val.isEmpty {
                let currentVal = (row.count > 1 ? row[1] : nil) ?? ""
                _ = try await send(["HSET", table.name, val, currentVal], database: table.database)
                _ = try await send(["HDEL", table.name, field], database: table.database)
            }
        case "list":
            if columnName == "value", let idxStr = row.first ?? nil, Int(idxStr) != nil {
                _ = try await send(["LSET", table.name, idxStr, val], database: table.database)
            }
        case "set":
            if columnName == "member", let old = row.first ?? nil, old != val {
                _ = try await send(["SREM", table.name, old], database: table.database)
                _ = try await send(["SADD", table.name, val], database: table.database)
            }
        case "zset":
            guard let member = row.first ?? nil else { return }
            if columnName == "score", Double(val) != nil {
                _ = try await send(["ZADD", table.name, val, member], database: table.database)
            } else if columnName == "member", val != member, !val.isEmpty {
                let score = (row.count > 1 ? row[1] : nil) ?? "0"
                _ = try await send(["ZREM", table.name, member], database: table.database)
                _ = try await send(["ZADD", table.name, score, val], database: table.database)
            }
        default:
            break
        }
    }

    public func deleteEntries(_ table: TableRef, rows: [[String?]]) async throws {
        try requireWritable()
        let type = try await keyType(table)
        switch type {
        case "hash":
            let fields = rows.compactMap { $0.first ?? nil }
            if !fields.isEmpty { _ = try await send(["HDEL", table.name] + fields, database: table.database) }
        case "set":
            let members = rows.compactMap { $0.first ?? nil }
            if !members.isEmpty { _ = try await send(["SREM", table.name] + members, database: table.database) }
        case "zset":
            let members = rows.compactMap { $0.first ?? nil }
            if !members.isEmpty { _ = try await send(["ZREM", table.name] + members, database: table.database) }
        case "stream":
            let ids = rows.compactMap { $0.first ?? nil }
            if !ids.isEmpty { _ = try await send(["XDEL", table.name] + ids, database: table.database) }
        default:
            break
        }
    }

    public func renameKey(_ table: TableRef, to newName: String) async throws {
        try requireWritable()
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != table.name else { return }
        _ = try await send(["RENAME", table.name, trimmed], database: table.database)
    }

    // MARK: - Command execution

    public func execute(_ text: String, database: String?, schema: String?, maxRows: Int) async throws -> [QueryResult] {
        let commands = try RedisCommandParser.parseScript(text)
        guard !commands.isEmpty else { return [] }
        var activeDB = database
        var results: [QueryResult] = []
        for (args, source) in commands {
            if config.readOnly && !RedisCommandParser.isReadOnlyCommand(args) {
                throw ScriptError(results: results, statement: source, underlying: DatabaseError(L("This connection is read-only")))
            }
            do {
                let (reply, elapsed) = try await measure { try await self.send(args, database: activeDB) }
                if args.first?.uppercased() == "SELECT", args.count >= 2 {
                    activeDB = "db\(args[1])"
                }
                results.append(Self.formatReply(reply, command: args, source: source, duration: elapsed, maxRows: maxRows))
            } catch {
                throw ScriptError(results: results, statement: source, underlying: error)
            }
        }
        return results
    }

    static func formatReply(_ reply: RESPValue, command: [String], source: String, duration: TimeInterval, maxRows: Int) -> QueryResult {
        let cmd = command.first?.uppercased() ?? ""
        switch reply {
        case .simpleString(let s):
            if s == "OK" { return QueryResult(statement: source, message: "OK", duration: duration) }
            return QueryResult(statement: source, columns: [ResultColumn(name: "result", typeName: "string")], rows: [[s]], duration: duration)

        case .integer(let i):
            return QueryResult(statement: source, columns: [ResultColumn(name: "result", typeName: "int")], rows: [[String(i)]], duration: duration)

        case .double(let d):
            return QueryResult(statement: source, columns: [ResultColumn(name: "result", typeName: "double")], rows: [["\(d)"]], duration: duration)

        case .boolean(let b):
            return QueryResult(statement: source, columns: [ResultColumn(name: "result", typeName: "bool")], rows: [[b ? "true" : "false"]], duration: duration)

        case .null:
            return QueryResult(statement: source, columns: [ResultColumn(name: "result", typeName: "null")], rows: [[nil]], duration: duration)

        case .bulkString:
            let text = reply.stringValue ?? ""
            if cmd == "INFO" {
                var section = ""
                var rows: [[String?]] = []
                for raw in text.components(separatedBy: .newlines) {
                    let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.isEmpty { continue }
                    if line.hasPrefix("#") {
                        section = line.dropFirst().trimmingCharacters(in: .whitespaces)
                    } else if let idx = line.firstIndex(of: ":") {
                        rows.append([section, String(line[..<idx]), String(line[line.index(after: idx)...])])
                    }
                }
                return QueryResult(
                    statement: source,
                    columns: [ResultColumn(name: "section", typeName: "string"), ResultColumn(name: "key", typeName: "string"), ResultColumn(name: "value", typeName: "string")],
                    rows: rows,
                    duration: duration
                )
            }
            return QueryResult(statement: source, columns: [ResultColumn(name: "value", typeName: "string")], rows: [[text]], duration: duration)

        case .array(let items):
            if ["HGETALL", "CONFIG"].contains(cmd) && items.count % 2 == 0 {
                var rows: [[String?]] = []
                var i = 0
                while i + 1 < items.count && rows.count < maxRows {
                    rows.append([items[i].displayString, items[i + 1].displayString])
                    i += 2
                }
                return QueryResult(
                    statement: source,
                    columns: [ResultColumn(name: "field", typeName: "string"), ResultColumn(name: "value", typeName: "string")],
                    rows: rows,
                    duration: duration,
                    isTruncated: items.count / 2 > maxRows
                )
            }
            let truncated = items.count > maxRows
            let rows: [[String?]] = items.prefix(maxRows).enumerated().map { idx, v in
                [String(idx + 1), v == .null ? nil : v.displayString]
            }
            return QueryResult(
                statement: source,
                columns: [ResultColumn(name: "index", typeName: "int"), ResultColumn(name: "value", typeName: "string")],
                rows: rows,
                duration: duration,
                isTruncated: truncated
            )

        case .map(let entries):
            let truncated = entries.count > maxRows
            let rows: [[String?]] = entries.prefix(maxRows).map { e in
                [e.key.displayString, e.value == .null ? nil : e.value.displayString]
            }
            return QueryResult(
                statement: source,
                columns: [ResultColumn(name: "key", typeName: "string"), ResultColumn(name: "value", typeName: "string")],
                rows: rows,
                duration: duration,
                isTruncated: truncated
            )

        case .error(let msg):
            return QueryResult(statement: source, message: msg, duration: duration)
        }
    }

    // MARK: - DDL & Activity

    public func truncate(_ table: TableRef) async throws {
        try requireWritable()
        let type = try await keyType(table)
        if type == "string" {
            _ = try await send(["SET", table.name, ""], database: table.database)
        } else {
            _ = try await send(["DEL", table.name], database: table.database)
        }
    }

    public func drop(_ table: TableRef) async throws {
        try requireWritable()
        _ = try await send(["DEL", table.name], database: table.database)
    }

    public func createDatabase(_ name: String) async throws {
        throw DatabaseError(L("Redis databases are numbered (db0, db1, …) by the server configuration."))
    }

    public func dropDatabase(_ name: String) async throws {
        try requireWritable()
        _ = try await send(["FLUSHDB"], database: name)
    }

    public func processList() async throws -> QueryResult {
        let (reply, elapsed) = try await measure { try await self.send(["CLIENT", "LIST"]) }
        let text = reply.stringValue ?? ""
        let colNames = ["id", "addr", "name", "db", "cmd", "age", "idle", "flags"]
        var rows: [[String?]] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            var kv: [String: String] = [:]
            for part in line.split(separator: " ") {
                let pair = part.split(separator: "=", maxSplits: 1)
                if pair.count == 2 { kv[String(pair[0])] = String(pair[1]) }
            }
            rows.append(colNames.map { kv[$0] })
        }
        return QueryResult(
            statement: "CLIENT LIST",
            columns: colNames.map { ResultColumn(name: $0, typeName: "string") },
            rows: rows,
            duration: elapsed
        )
    }

    public func killProcess(_ id: String) async throws {
        try requireWritable()
        _ = try await send(["CLIENT", "KILL", "ID", id])
    }

    // MARK: - Backup & Restore

    /// Scans all keys in a Redis database without the sidebar preview cap.
    public func scanAllKeys(in database: String, batchSize: Int = 500) async throws -> [String] {
        var cursor = "0"
        var keys: [String] = []
        var seen = Set<String>()
        let countStr = String(max(50, batchSize))
        repeat {
            try Task.checkCancellation()
            let reply = try await send(["SCAN", cursor, "COUNT", countStr], database: database)
            guard let pair = reply.arrayValue, pair.count == 2 else { break }
            cursor = pair[0].stringValue ?? "0"
            if let batch = pair[1].arrayValue {
                for item in batch {
                    if let k = item.stringValue, seen.insert(k).inserted {
                        keys.append(k)
                    }
                }
            }
        } while cursor != "0"
        keys.sort()
        return keys
    }

    /// Exports complete Redis commands to recreate a single key (all elements + exact millisecond PTTL).
    public func exportKeyCommands(_ key: String, in database: String, includeDrop: Bool) async throws -> [String] {
        let type = (try await send(["TYPE", key], database: database).stringValue) ?? "none"
        if type == "none" { return [] }
        let pttl = (try? await send(["PTTL", key], database: database).intValue) ?? -1
        let qk = RedisCommandParser.quoteArg(key)
        var lines: [String] = []
        if includeDrop {
            lines.append("DEL \(qk)")
        }

        switch type {
        case "string":
            let v = (try await send(["GET", key], database: database).stringValue) ?? ""
            lines.append("SET \(qk) \(RedisCommandParser.quoteArg(v))")

        case "hash":
            var cursor = "0"
            repeat {
                try Task.checkCancellation()
                let reply = try await send(["HSCAN", key, cursor, "COUNT", "200"], database: database)
                guard let pair = reply.arrayValue, pair.count == 2 else { break }
                cursor = pair[0].stringValue ?? "0"
                if let batch = pair[1].arrayValue, !batch.isEmpty {
                    var parts = ["HSET", qk]
                    for item in batch { parts.append(RedisCommandParser.quoteArg(item.stringValue ?? "")) }
                    lines.append(parts.joined(separator: " "))
                }
            } while cursor != "0"

        case "list":
            var start = 0
            let step = 200
            while true {
                try Task.checkCancellation()
                let batch = try await send(["LRANGE", key, String(start), String(start + step - 1)], database: database).arrayValue ?? []
                if batch.isEmpty { break }
                let vals = batch.map { RedisCommandParser.quoteArg($0.stringValue ?? "") }.joined(separator: " ")
                lines.append("RPUSH \(qk) \(vals)")
                if batch.count < step { break }
                start += step
            }

        case "set":
            var cursor = "0"
            repeat {
                try Task.checkCancellation()
                let reply = try await send(["SSCAN", key, cursor, "COUNT", "200"], database: database)
                guard let pair = reply.arrayValue, pair.count == 2 else { break }
                cursor = pair[0].stringValue ?? "0"
                if let batch = pair[1].arrayValue, !batch.isEmpty {
                    let vals = batch.map { RedisCommandParser.quoteArg($0.stringValue ?? "") }.joined(separator: " ")
                    lines.append("SADD \(qk) \(vals)")
                }
            } while cursor != "0"

        case "zset":
            var cursor = "0"
            repeat {
                try Task.checkCancellation()
                let reply = try await send(["ZSCAN", key, cursor, "COUNT", "200"], database: database)
                guard let pair = reply.arrayValue, pair.count == 2 else { break }
                cursor = pair[0].stringValue ?? "0"
                if let batch = pair[1].arrayValue, batch.count >= 2 {
                    var parts = ["ZADD", qk]
                    var i = 0
                    while i + 1 < batch.count {
                        parts.append(batch[i + 1].stringValue ?? "0")
                        parts.append(RedisCommandParser.quoteArg(batch[i].stringValue ?? ""))
                        i += 2
                    }
                    lines.append(parts.joined(separator: " "))
                }
            } while cursor != "0"

        case "stream":
            var lastID = "-"
            while true {
                try Task.checkCancellation()
                let rangeStart = lastID == "-" ? "-" : "(\(lastID)"
                let arr = try await send(["XRANGE", key, rangeStart, "+", "COUNT", "200"], database: database).arrayValue ?? []
                if arr.isEmpty { break }
                for entry in arr {
                    guard let parts = entry.arrayValue, parts.count >= 2, let id = parts[0].stringValue else { continue }
                    lastID = id
                    var cmdParts = ["XADD", qk, id]
                    if let fields = parts[1].arrayValue {
                        for f in fields { cmdParts.append(RedisCommandParser.quoteArg(f.stringValue ?? "")) }
                    }
                    lines.append(cmdParts.joined(separator: " "))
                }
                if arr.count < 200 { break }
            }

        default:
            lines.append("# Unsupported Redis type '\(type)' for key \(qk)")
        }

        if pttl > 0 {
            lines.append("PEXPIRE \(qk) \(pttl)")
        }
        return lines
    }

    public func executeRestoreCommand(_ args: [String], database: String?) async throws {
        try requireWritable()
        guard !args.isEmpty else { return }
        _ = try await send(args, database: database)
    }
}
