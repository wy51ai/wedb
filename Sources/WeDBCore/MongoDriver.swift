import BSON
import Foundation
import Logging
import MongoClient
import MongoCore
import MongoKitten

public final class MongoDriver: DatabaseDriver, @unchecked Sendable {
    public let config: ConnectionConfig

    private let stateLock = NSLock()
    private var cluster: MongoCluster?
    private let logger: Logger = {
        var l = Logger(label: "wedb.mongo")
        l.logLevel = .critical
        return l
    }()

    public init(config: ConnectionConfig) {
        self.config = config
    }

    // MARK: Connection

    func settings() throws -> ConnectionSettings {
        if !config.uri.trimmingCharacters(in: .whitespaces).isEmpty {
            let extracted = ConnectionURLParser.extractCredentials(fromURI: config.uri.trimmingCharacters(in: .whitespaces))
            var s = try ConnectionSettings(extracted.uri)
            if s.targetDatabase == nil { s.targetDatabase = config.database.isEmpty ? "admin" : config.database }
            if s.authenticationSource == nil, !config.authSource.isEmpty { s.authenticationSource = config.authSource }
            let effectiveUser = config.username.isEmpty ? extracted.username : config.username
            let effectivePassword = config.password.isEmpty ? extracted.password : config.password
            if !effectiveUser.isEmpty {
                switch s.queryParameters["authMechanism"]?.uppercased() {
                case "SCRAM_SHA_1", "SCRAM-SHA-1":
                    s.authentication = .scramSha1(username: effectiveUser, password: effectivePassword)
                case "SCRAM_SHA_256", "SCRAM-SHA-256":
                    s.authentication = .scramSha256(username: effectiveUser, password: effectivePassword)
                case "MONGODB_CR", "MONGODB-CR":
                    s.authentication = .mongoDBCR(username: effectiveUser, password: effectivePassword)
                default:
                    s.authentication = .auto(username: effectiveUser, password: effectivePassword)
                }
            }
            s.connectTimeout = TimeInterval(config.connectTimeout)
            return s
        }
        let auth: ConnectionSettings.Authentication = config.username.isEmpty
            ? .unauthenticated
            : .auto(username: config.username, password: config.password)
        var s = ConnectionSettings(
            authentication: auth,
            authenticationSource: config.authSource.isEmpty ? (config.username.isEmpty ? nil : "admin") : config.authSource,
            hosts: [.init(hostname: config.host, port: config.port)],
            targetDatabase: config.database.isEmpty ? "admin" : config.database,
            useSSL: config.sslMode != .disable,
            verifySSLCertificates: config.sslMode == .verifyFull,
            maximumNumberOfConnections: 4,
            connectTimeout: TimeInterval(config.connectTimeout),
            socketTimeout: 600,
            applicationName: "WeDB"
        )
        s.queryParameters["directConnection"] = "true"
        return s
    }

    private func pool() async throws -> MongoCluster {
        if let c = stateLock.withLock({ cluster }) { return c }
        let s = try settings()
        let logger = self.logger
        let c = try await withTimeout(seconds: config.connectTimeout + 2) {
            try await MongoCluster(connectingTo: s, logger: logger)
        }
        stateLock.withLock { cluster = c }
        return c
    }

    public func connect() async throws {
        _ = try await command(["ping": Int32(1)], db: "admin")
    }

    public func disconnect() async {
        let c = stateLock.withLock { () -> MongoCluster? in
            let c = cluster
            cluster = nil
            return c
        }
        await c?.disconnect()
    }

    var defaultDatabase: String {
        if !config.database.isEmpty { return config.database }
        if let s = try? settings(), let db = s.targetDatabase, !config.uri.isEmpty { return db }
        return "test"
    }

    // MARK: Commands

    @discardableResult
    public func command(_ cmd: Document, db: String) async throws -> Document {
        let cluster = try await pool()
        let connection = try await cluster.next(for: .writable)
        let reply = try await connection.execute(cmd, namespace: MongoNamespace(to: "$cmd", inDatabase: db))
        guard let doc = reply.documents.first else { throw DatabaseError(L("Empty reply from server")) }
        if let ok = Self.number(doc["ok"]), ok != 1 {
            let msg = doc["errmsg"] as? String ?? L("Command failed")
            let code = doc["codeName"] as? String
            throw DatabaseError(code.map { "\($0): \(msg)" } ?? msg)
        }
        if let errors = doc["writeErrors"] as? Document, let first = errors.values.first as? Document {
            throw DatabaseError(L("Write error {0}: {1}", Self.number(first["code"]).map { String(Int($0)) } ?? "", first["errmsg"] as? String ?? ""))
        }
        if let wc = doc["writeConcernError"] as? Document {
            throw DatabaseError(L("Write concern error: {0}", wc["errmsg"] as? String ?? ""))
        }
        return doc
    }

    static func number(_ p: Primitive?) -> Double? {
        switch p {
        case let v as Int32: return Double(v)
        case let v as Int: return Double(v)
        case let v as Double: return v
        case let v as Bool: return v ? 1 : 0
        default: return nil
        }
    }

    static func int(_ p: Primitive?) -> Int? { number(p).map { Int($0) } }

    /// Runs a cursor-returning command and drains up to `limit` documents.
    func cursorCommand(_ cmd: Document, db: String, limit: Int) async throws -> (docs: [Document], truncated: Bool) {
        let reply = try await command(cmd, db: db)
        guard let cursor = reply["cursor"] as? Document else { return ([reply], false) }
        var docs = ((cursor["firstBatch"] as? Document)?.values ?? []).compactMap { $0 as? Document }
        var cursorID = Self.cursorID(cursor["id"])
        let ns = cursor["ns"] as? String ?? ""
        let collection = ns.split(separator: ".", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        while cursorID != 0 && docs.count < limit {
            let more = try await command(["getMore": cursorID, "collection": collection, "batchSize": Int32(min(1000, max(1, limit - docs.count)))], db: db)
            guard let c = more["cursor"] as? Document else { break }
            docs += ((c["nextBatch"] as? Document)?.values ?? []).compactMap { $0 as? Document }
            cursorID = Self.cursorID(c["id"])
        }
        var truncated = false
        if docs.count > limit {
            docs = Array(docs.prefix(limit))
            truncated = true
        }
        if cursorID != 0 {
            truncated = true
            _ = try? await command(["killCursors": collection, "cursors": [cursorID] as Document], db: db)
        }
        return (docs, truncated)
    }

    static func cursorID(_ p: Primitive?) -> Int {
        switch p {
        case let v as Int: return v
        case let v as Int32: return Int(v)
        default: return 0
        }
    }

    // MARK: Results

    public static func documentsResult(_ docs: [Document], statement: String, duration: TimeInterval, truncated: Bool = false) -> QueryResult {
        var keys: [String] = []
        var seen = Set<String>()
        for d in docs {
            for k in d.keys where !seen.contains(k) {
                seen.insert(k)
                keys.append(k)
            }
        }
        if let idx = keys.firstIndex(of: "_id"), idx != 0 {
            keys.remove(at: idx)
            keys.insert("_id", at: 0)
        }
        var types: [String] = Array(repeating: "", count: keys.count)
        let rows: [[String?]] = docs.map { doc in
            keys.enumerated().map { idx, k in
                guard let v = doc[k] else { return nil }
                if types[idx].isEmpty { types[idx] = BSONText.typeName(v) }
                if v is Null { return nil }
                return BSONText.cell(v)
            }
        }
        return QueryResult(
            statement: statement,
            columns: zip(keys, types).map { ResultColumn(name: $0, typeName: $1) },
            rows: rows,
            duration: duration,
            isTruncated: truncated,
            documents: docs.map { BSONText.format($0) }
        )
    }

    // MARK: Metadata

    public func serverVersion() async throws -> String {
        let info = try await command(["buildInfo": Int32(1)], db: "admin")
        return "MongoDB " + (info["version"] as? String ?? "?")
    }

    public func databases() async throws -> [String] {
        do {
            let r = try await command(["listDatabases": Int32(1), "nameOnly": true, "authorizedDatabases": true], db: "admin")
            let names = ((r["databases"] as? Document)?.values ?? []).compactMap { ($0 as? Document)?["name"] as? String }
            return names.sorted()
        } catch {
            if !config.database.isEmpty { return [config.database] }
            throw error
        }
    }

    public func schemas(in database: String) async throws -> [String] { [] }

    public func objects(in database: String, schema: String?) async throws -> [DBObject] {
        let (docs, _) = try await cursorCommand(["listCollections": Int32(1), "authorizedCollections": true, "nameOnly": false], db: database, limit: 100_000)
        return docs.compactMap { d -> DBObject? in
            guard let name = d["name"] as? String else { return nil }
            let type = d["type"] as? String ?? "collection"
            let kind: DBObjectKind = type == "view" ? .view : (name.hasPrefix("system.") ? .systemCollection : .collection)
            return DBObject(name: name, kind: kind)
        }.sorted { $0.name < $1.name }
    }

    public func structure(of table: TableRef) async throws -> TableStructure {
        var columns: [ColumnInfo] = []
        let (sample, _) = try await cursorCommand([
            "aggregate": table.name,
            "pipeline": [["$sample": ["size": Int32(200)] as Document] as Document] as Document,
            "cursor": ["batchSize": Int32(200)] as Document,
        ], db: table.database, limit: 200)
        var order: [String] = []
        var typeSets: [String: [String]] = [:]
        var counts: [String: Int] = [:]
        for d in sample {
            for (k, v) in d {
                if typeSets[k] == nil { order.append(k); typeSets[k] = [] }
                let t = BSONText.typeName(v)
                if !typeSets[k]!.contains(t) { typeSets[k]!.append(t) }
                counts[k, default: 0] += 1
            }
        }
        if let idx = order.firstIndex(of: "_id") { order.remove(at: idx); order.insert("_id", at: 0) }
        for k in order {
            let pct = sample.isEmpty ? 0 : Int((Double(counts[k] ?? 0) / Double(sample.count) * 100).rounded())
            columns.append(ColumnInfo(name: k, dataType: typeSets[k]!.joined(separator: " | "), nullable: pct < 100 || typeSets[k]!.contains("null"),
                                      isPrimaryKey: k == "_id", extra: L("in {0}% of {1} sampled docs", pct, sample.count)))
        }
        var indexes: [IndexInfo] = []
        var ddl = ""
        if table.kind != .view {
            let (idx, _) = try await cursorCommand(["listIndexes": table.name], db: table.database, limit: 10_000)
            for d in idx {
                let name = d["name"] as? String ?? ""
                let keyDoc = d["key"] as? Document ?? Document()
                var opts = d
                _ = opts.removeValue(forKey: "v")
                _ = opts.removeValue(forKey: "key")
                indexes.append(IndexInfo(
                    name: name,
                    columns: keyDoc.pairs.map { "\($0.key): \(BSONText.format($0.value, pretty: false))" },
                    isUnique: (d["unique"] as? Bool) == true || name == "_id_",
                    isPrimary: name == "_id_",
                    definition: BSONText.format(opts, pretty: false)
                ))
                if name != "_id_" {
                    ddl += "\ndb.getCollection(\(BSONText.quote(table.name))).createIndex(\(BSONText.format(keyDoc, pretty: false)), \(BSONText.format(opts, pretty: false)));"
                }
            }
        }
        let (info, _) = try await cursorCommand(["listCollections": Int32(1), "filter": ["name": table.name] as Document], db: table.database, limit: 1)
        let options = info.first?["options"] as? Document ?? Document()
        ddl = "db.createCollection(\(BSONText.quote(table.name))\(options.keys.isEmpty ? "" : ", " + BSONText.format(options)));" + ddl
        return TableStructure(columns: columns, indexes: indexes, foreignKeys: [], ddl: ddl)
    }

    // MARK: Data

    public func fetch(_ table: TableRef, page: PageRequest) async throws -> QueryResult {
        let filter = try ShellParser.parseDocument(page.filter)
        let projection = try ShellParser.parseDocument(page.projection)
        var cmd: Document = ["find": table.name, "filter": filter]
        if !projection.keys.isEmpty { cmd["projection"] = projection }
        if !page.sort.isEmpty {
            var sort = Document()
            for s in page.sort { sort[s.column] = Int32(s.ascending ? 1 : -1) }
            cmd["sort"] = sort
        }
        cmd["skip"] = Int32(page.offset)
        cmd["limit"] = Int32(page.limit)
        cmd["batchSize"] = Int32(min(page.limit, 1000))
        let statement = "db.getCollection(\(BSONText.quote(table.name))).find(\(BSONText.format(filter, pretty: false)))"
        let ((docs, _), elapsed) = try await measure { try await cursorCommand(cmd, db: table.database, limit: page.limit) }
        return Self.documentsResult(docs, statement: statement, duration: elapsed)
    }

    public func count(_ table: TableRef, filter: String) async throws -> Int {
        let f = try ShellParser.parseDocument(filter)
        let r = try await command(["count": table.name, "query": f], db: table.database)
        return Self.int(r["n"]) ?? 0
    }

    func requireWritable() throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
    }

    public func insertDocument(_ table: TableRef, text: String) async throws -> String {
        try requireWritable()
        var doc = try ShellParser.parseDocument(text)
        if doc["_id"] == nil { doc.insert(ObjectId(), forKey: "_id", at: 0) }
        try await command(["insert": table.name, "documents": [doc] as Document], db: table.database)
        return BSONText.format(doc["_id"]!, pretty: false)
    }

    func idFilter(_ documentText: String) throws -> Document {
        let doc = try ShellParser.parseDocument(documentText)
        guard let id = doc["_id"] else { throw DatabaseError(L("Document has no _id field")) }
        return ["_id": id]
    }

    public func replaceDocument(_ table: TableRef, original: String, newText: String) async throws {
        try requireWritable()
        let filter = try idFilter(original)
        var replacement = try ShellParser.parseDocument(newText)
        if let newID = replacement["_id"], !newID.equals(filter["_id"]!) {
            throw DatabaseError(L("_id cannot be changed"))
        }
        _ = replacement.removeValue(forKey: "_id")
        let r = try await command(["update": table.name, "updates": [["q": filter, "u": replacement, "multi": false] as Document] as Document], db: table.database)
        if Self.int(r["n"]) == 0 { throw DatabaseError(L("Document not found (it may have been deleted)")) }
    }

    /// Updates one top-level field. `newText` nil sets null. Text is parsed with the original value's type in mind.
    public func updateField(_ table: TableRef, document: String, field: String, newText: String?) async throws {
        try requireWritable()
        let doc = try ShellParser.parseDocument(document)
        guard let id = doc["_id"] else { throw DatabaseError(L("Document has no _id field")) }
        if field == "_id" { throw DatabaseError(L("_id cannot be changed")) }
        let value = Self.coerce(newText, like: doc[field])
        let r = try await command(["update": table.name, "updates": [["q": ["_id": id] as Document, "u": ["$set": [field: value] as Document] as Document] as Document] as Document], db: table.database)
        if Self.int(r["n"]) == 0 { throw DatabaseError(L("Document not found (it may have been deleted)")) }
    }

    public static func coerce(_ text: String?, like original: Primitive?) -> Primitive {
        guard let text else { return Null() }
        switch original {
        case is String, nil, is Null:
            if original is String || original == nil { return text }
            return (try? ShellParser.parseValue(text)) ?? text
        case is ObjectId:
            if let o = ObjectId(text) { return o }
        case is Date:
            if let d = BSONText.parseDate(text) { return d }
        case is Int32:
            if let v = Int32(text) { return v }
        case is Int:
            if let v = Int(text) { return v }
        case is Double:
            if let v = Double(text) { return v }
        case is Decimal128:
            if let v = BSONText.parseDecimal(text) { return v }
        case is Bool:
            if text == "true" { return true }
            if text == "false" { return false }
        default:
            break
        }
        return (try? ShellParser.parseValue(text)) ?? text
    }

    public func deleteDocuments(_ table: TableRef, documents: [String]) async throws -> Int {
        try requireWritable()
        var ids = Document(isArray: true)
        for d in documents { ids.append(try idFilter(d)["_id"]!) }
        let r = try await command(["delete": table.name, "deletes": [["q": ["_id": ["$in": ids] as Document] as Document, "limit": Int32(0)] as Document] as Document], db: table.database)
        return Self.int(r["n"]) ?? 0
    }

    public func createCollection(_ name: String, database: String) async throws {
        try requireWritable()
        try await command(["create": name], db: database)
    }

    public func renameCollection(_ table: TableRef, to newName: String) async throws {
        try requireWritable()
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != table.name else { return }
        try await command(["renameCollection": "\(table.database).\(table.name)", "to": "\(table.database).\(trimmed)"], db: "admin")
    }

    public func createIndex(_ table: TableRef, keys: [MongoIndexKeyDraft], name: String = "", unique: Bool = false) async throws {
        try requireWritable()
        let valid = keys.map { MongoIndexKeyDraft(field: $0.field.trimmingCharacters(in: .whitespacesAndNewlines), direction: $0.direction) }
            .filter { !$0.field.isEmpty }
        guard !valid.isEmpty else { throw DatabaseError(L("Add at least one index field")) }
        var keyDoc = Document()
        for k in valid { keyDoc[k.field] = k.direction }
        let idxName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? valid.map { "\($0.field)_\($0.direction)" }.joined(separator: "_")
            : name.trimmingCharacters(in: .whitespacesAndNewlines)
        var index: Document = ["key": keyDoc, "name": idxName]
        if unique { index["unique"] = true }
        try await command(["createIndexes": table.name, "indexes": [index] as Document], db: table.database)
    }

    public func dropIndex(_ table: TableRef, name: String) async throws {
        try requireWritable()
        try await command(["dropIndexes": table.name, "index": name], db: table.database)
    }

    // MARK: Shell execution

    public func execute(_ text: String, database: String?, schema: String?, maxRows: Int) async throws -> [QueryResult] {
        let statements = try ShellParser.parseScript(text)
        var db = database?.isEmpty == false ? database! : defaultDatabase
        var results: [QueryResult] = []
        for (statement, source) in statements {
            do {
                let (r, elapsed) = try await measure { try await run(statement, db: &db, maxRows: maxRows, source: source) }
                var result = r
                result.duration = elapsed
                results.append(result)
            } catch {
                throw ScriptError(results: results, statement: source, underlying: error)
            }
        }
        return results
    }

    static let writeMethods: Set<String> = [
        "insertOne", "insertMany", "insert", "updateOne", "updateMany", "update", "replaceOne", "deleteOne", "deleteMany", "remove",
        "drop", "createIndex", "createIndexes", "dropIndex", "dropIndexes", "renameCollection", "findOneAndUpdate", "findOneAndReplace", "findOneAndDelete",
        "createCollection", "dropDatabase",
    ]

    private func run(_ statement: MongoShellStatement, db: inout String, maxRows: Int, source: String) async throws -> QueryResult {
        switch statement {
        case .showDatabases:
            let r = try await command(["listDatabases": Int32(1), "authorizedDatabases": true], db: "admin")
            let dbs = ((r["databases"] as? Document)?.values ?? []).compactMap { $0 as? Document }
            return Self.documentsResult(dbs, statement: source, duration: 0)
        case .showCollections:
            let objs = try await objects(in: db, schema: nil)
            return QueryResult(statement: source, columns: [ResultColumn(name: "name", typeName: "string"), ResultColumn(name: "type", typeName: "string")],
                               rows: objs.map { [$0.name, $0.kind == .view ? "view" : "collection"] })
        case .use(let name):
            db = name
            return QueryResult(statement: source, message: L("switched to db {0}", name))
        case let .dbMethod(name, args):
            if Self.writeMethods.contains(name) { try requireWritable() }
            return try await runDBMethod(name, args: args, db: db, source: source, maxRows: maxRows)
        case let .collection(coll, method, args, chain):
            if Self.writeMethods.contains(method) { try requireWritable() }
            return try await runCollectionMethod(coll, method: method, args: args, chain: chain, db: db, source: source, maxRows: maxRows)
        }
    }

    private func single(_ doc: Document, _ source: String) -> QueryResult {
        Self.documentsResult([doc], statement: source, duration: 0)
    }

    static let readOnlyCommands: Set<String> = [
        "ping", "hello", "ismaster", "buildinfo", "hostinfo", "serverstatus", "dbstats", "collstats",
        "datasize", "listdatabases", "listcollections", "listindexes", "find", "count", "distinct",
        "explain", "currentop", "connectionstatus", "usersinfo", "rolesinfo", "whatsmyuri",
        "replsetgetstatus", "validate", "top", "features", "getcmdlineopts", "getparameter",
    ]

    private func runDBMethod(_ name: String, args: [Primitive], db: String, source: String, maxRows: Int) async throws -> QueryResult {
        func arg(_ i: Int) -> Primitive? { i < args.count ? args[i] : nil }
        switch name {
        case "runCommand", "adminCommand":
            var cmd: Document
            if let d = arg(0) as? Document { cmd = d } else if let s = arg(0) as? String { cmd = [s: Int32(1)] } else { throw DatabaseError(L("{0} expects a document", name)) }
            let cmdName = cmd.keys.first?.lowercased() ?? ""
            if cmdName == "aggregate" {
                if let pipeline = cmd["pipeline"] as? Document,
                   pipeline.values.contains(where: { ($0 as? Document)?.keys.first.map { $0 == "$out" || $0 == "$merge" } ?? false }) {
                    try requireWritable()
                }
            } else if !Self.readOnlyCommands.contains(cmdName) {
                try requireWritable()
            }
            let target = name == "adminCommand" ? "admin" : db
            if cmd["cursor"] != nil || cmd.keys.first == "find" || cmd.keys.first == "aggregate" || cmd.keys.first == "listCollections" || cmd.keys.first == "listIndexes" {
                let (docs, truncated) = try await cursorCommand(cmd, db: target, limit: maxRows)
                return Self.documentsResult(docs, statement: source, duration: 0, truncated: truncated)
            }
            return single(try await command(cmd, db: target), source)
        case "getName":
            return QueryResult(statement: source, columns: [ResultColumn(name: "name")], rows: [[db]])
        case "stats":
            return single(try await command(["dbStats": Int32(1)], db: db), source)
        case "version":
            return QueryResult(statement: source, columns: [ResultColumn(name: "version")], rows: [[try await serverVersion()]])
        case "serverStatus":
            return single(try await command(["serverStatus": Int32(1)], db: "admin"), source)
        case "hostInfo":
            return single(try await command(["hostInfo": Int32(1)], db: "admin"), source)
        case "currentOp":
            return single(try await command(["currentOp": Int32(1)], db: "admin"), source)
        case "getCollectionNames":
            let objs = try await objects(in: db, schema: nil)
            return QueryResult(statement: source, columns: [ResultColumn(name: "name")], rows: objs.map { [$0.name] })
        case "getCollectionInfos":
            var cmd: Document = ["listCollections": Int32(1)]
            if let f = arg(0) as? Document { cmd["filter"] = f }
            let (docs, _) = try await cursorCommand(cmd, db: db, limit: maxRows)
            return Self.documentsResult(docs, statement: source, duration: 0)
        case "createCollection":
            guard let n = arg(0) as? String else { throw DatabaseError(L("createCollection expects a name")) }
            var cmd: Document = ["create": n]
            if let opts = arg(1) as? Document { for (k, v) in opts { cmd[k] = v } }
            try await command(cmd, db: db)
            return QueryResult(statement: source, message: L("Collection {0} created", n))
        case "createView":
            guard let n = arg(0) as? String, let on = arg(1) as? String, let pipeline = arg(2) as? Document else { throw DatabaseError("createView(name, source, pipeline)") }
            try requireWritable()
            try await command(["create": n, "viewOn": on, "pipeline": pipeline], db: db)
            return QueryResult(statement: source, message: L("View {0} created", n))
        case "dropDatabase":
            try await command(["dropDatabase": Int32(1)], db: db)
            return QueryResult(statement: source, message: L("Database {0} dropped", db))
        case "getUsers":
            return single(try await command(["usersInfo": Int32(1)], db: db), source)
        default:
            throw DatabaseError(L("Unsupported method db.{0}()", name))
        }
    }

    private func runCollectionMethod(_ coll: String, method: String, args: [Primitive], chain: [(name: String, args: [Primitive])], db: String, source: String, maxRows: Int) async throws -> QueryResult {
        func arg(_ i: Int) -> Primitive? { i < args.count ? args[i] : nil }
        func doc(_ i: Int) throws -> Document {
            guard let p = arg(i) else { return Document() }
            guard let d = p as? Document, !d.isArray else { throw DatabaseError(L("Argument {0} of {1}() must be a document", i + 1, method)) }
            return d
        }
        func options(_ i: Int) throws -> Document { try doc(i) }

        switch method {
        case "find", "findOne":
            var cmd: Document = ["find": coll, "filter": try doc(0)]
            let projection = try doc(1)
            if !projection.keys.isEmpty { cmd["projection"] = projection }
            var limit: Int? = method == "findOne" ? 1 : nil
            var countOnly = false
            var explain = false
            for (name, cargs) in chain {
                switch name {
                case "sort": cmd["sort"] = cargs.first
                case "limit": if let n = Self.int(cargs.first), n != 0 { limit = abs(n) }
                case "skip": if let n = Self.int(cargs.first) { cmd["skip"] = Int32(n) }
                case "projection", "project": cmd["projection"] = cargs.first
                case "hint": cmd["hint"] = cargs.first
                case "collation": cmd["collation"] = cargs.first
                case "maxTimeMS": cmd["maxTimeMS"] = cargs.first
                case "count", "size", "itcount": countOnly = true
                case "explain": explain = true
                case "pretty", "toArray", "batchSize", "allowDiskUse", "comment": break
                default: throw DatabaseError(L("Unsupported cursor method .{0}()", name))
                }
            }
            if countOnly {
                var c: Document = ["count": coll, "query": cmd["filter"] ?? Document()]
                if let s = cmd["skip"] { c["skip"] = s }
                if let l = limit { c["limit"] = Int32(l) }
                let r = try await command(c, db: db)
                return QueryResult(statement: source, columns: [ResultColumn(name: "count", typeName: "int")], rows: [[String(Self.int(r["n"]) ?? 0)]])
            }
            if let l = limit { cmd["limit"] = Int32(l) }
            if explain {
                return single(try await command(["explain": cmd, "verbosity": "queryPlanner"], db: db), source)
            }
            cmd["batchSize"] = Int32(min(limit ?? 1000, 1000))
            let (docs, truncated) = try await cursorCommand(cmd, db: db, limit: min(limit ?? maxRows, maxRows))
            return Self.documentsResult(docs, statement: source, duration: 0, truncated: truncated)

        case "aggregate":
            guard let pipeline = arg(0) as? Document, pipeline.isArray || pipeline.keys.isEmpty else { throw DatabaseError(L("aggregate expects a pipeline array")) }
            var cmd: Document = ["aggregate": coll, "pipeline": Document(elements: pipeline.pairs.map { ($0.key, $0.value) }, isArray: true), "cursor": ["batchSize": Int32(1000)] as Document]
            for (k, v) in try options(1) where k != "cursor" { cmd[k] = v }
            if chain.contains(where: { $0.name == "explain" }) {
                cmd["cursor"] = nil
                return single(try await command(["explain": cmd, "verbosity": "queryPlanner"], db: db), source)
            }
            let writes = pipeline.values.contains { ($0 as? Document)?.keys.first.map { $0 == "$out" || $0 == "$merge" } ?? false }
            if writes { try requireWritable() }
            let (docs, truncated) = try await cursorCommand(cmd, db: db, limit: maxRows)
            return Self.documentsResult(docs, statement: source, duration: 0, truncated: truncated)

        case "countDocuments", "count":
            var cmd: Document = ["count": coll, "query": try doc(0)]
            for (k, v) in try options(1) { cmd[k] = v }
            let r = try await command(cmd, db: db)
            return QueryResult(statement: source, columns: [ResultColumn(name: "count", typeName: "int")], rows: [[String(Self.int(r["n"]) ?? 0)]])

        case "estimatedDocumentCount":
            let r = try await command(["count": coll], db: db)
            return QueryResult(statement: source, columns: [ResultColumn(name: "count", typeName: "int")], rows: [[String(Self.int(r["n"]) ?? 0)]])

        case "distinct":
            guard let key = arg(0) as? String else { throw DatabaseError(L("distinct expects a field name")) }
            let r = try await command(["distinct": coll, "key": key, "query": try doc(1)], db: db)
            let values = (r["values"] as? Document)?.values ?? []
            return QueryResult(statement: source, columns: [ResultColumn(name: key, typeName: values.first.map(BSONText.typeName) ?? "")],
                               rows: values.map { [$0 is Null ? nil : BSONText.cell($0)] })

        case "insertOne", "insert", "insertMany":
            var docs: [Document]
            if let d = arg(0) as? Document, d.isArray {
                docs = d.values.compactMap { $0 as? Document }
            } else {
                docs = [try doc(0)]
            }
            for k in docs.indices where docs[k]["_id"] == nil { docs[k].insert(ObjectId(), forKey: "_id", at: 0) }
            var cmd: Document = ["insert": coll, "documents": Document(elements: docs.enumerated().map { (String($0.offset), $0.element as Primitive) }, isArray: true)]
            for (k, v) in try options(1) { cmd[k] = v }
            let r = try await command(cmd, db: db)
            let ids = docs.map { BSONText.format($0["_id"]!, pretty: false) }
            return QueryResult(statement: source, affectedRows: Self.int(r["n"]),
                               message: ids.count <= 5 ? L("Inserted {0}", ids.joined(separator: ", ")) : L("Inserted {0} documents", ids.count))

        case "updateOne", "updateMany", "replaceOne", "update":
            let filter = try doc(0)
            guard let update = arg(1) as? Document else { throw DatabaseError(L("{0} expects an update document", method)) }
            let opts = try options(2)
            var multi = method == "updateMany"
            if method == "update", let m = opts["multi"] as? Bool { multi = m }
            if method == "replaceOne", update.keys.contains(where: { $0.hasPrefix("$") }) {
                throw DatabaseError(L("Replacement document must not contain update operators"))
            }
            if method == "updateOne" || method == "updateMany", !update.isArray, update.keys.contains(where: { !$0.hasPrefix("$") }) {
                throw DatabaseError(L("Update document requires atomic operators like $set"))
            }
            var u: Document = ["q": filter, "u": update, "multi": multi]
            if let upsert = opts["upsert"] { u["upsert"] = upsert }
            if let af = opts["arrayFilters"] { u["arrayFilters"] = af }
            if let h = opts["hint"] { u["hint"] = h }
            let r = try await command(["update": coll, "updates": [u] as Document], db: db)
            var msg = L("Matched {0}, modified {1}", Self.int(r["n"]) ?? 0, Self.int(r["nModified"]) ?? 0)
            if let ups = r["upserted"] as? Document, let first = ups.values.first as? Document, let id = first["_id"] {
                msg += L(", upserted {0}", BSONText.format(id, pretty: false))
            }
            return QueryResult(statement: source, affectedRows: Self.int(r["nModified"]), message: msg)

        case "deleteOne", "deleteMany", "remove":
            let filter = try doc(0)
            var limit: Int32 = method == "deleteOne" ? 1 : 0
            if method == "remove", let o = arg(1) as? Bool, o { limit = 1 }
            let r = try await command(["delete": coll, "deletes": [["q": filter, "limit": limit] as Document] as Document], db: db)
            return QueryResult(statement: source, affectedRows: Self.int(r["n"]), message: L("Deleted {0}", Self.int(r["n"]) ?? 0))

        case "findOneAndUpdate", "findOneAndReplace", "findOneAndDelete":
            var cmd: Document = ["findAndModify": coll, "query": try doc(0)]
            let optIndex: Int
            if method == "findOneAndDelete" {
                cmd["remove"] = true
                optIndex = 1
            } else {
                cmd["update"] = arg(1)
                optIndex = 2
            }
            let opts = try options(optIndex)
            if let s = opts["sort"] { cmd["sort"] = s }
            if let p = opts["projection"] { cmd["fields"] = p }
            if let u = opts["upsert"] { cmd["upsert"] = u }
            if let rd = opts["returnDocument"] as? String { cmd["new"] = rd == "after" }
            if let rn = opts["returnNewDocument"] as? Bool { cmd["new"] = rn }
            let r = try await command(cmd, db: db)
            if let v = r["value"] as? Document { return single(v, source) }
            return QueryResult(statement: source, message: L("No document matched"))

        case "drop":
            try await command(["drop": coll], db: db)
            return QueryResult(statement: source, message: L("Collection {0} dropped", coll))

        case "createIndex":
            let keys = try doc(0)
            var index = try options(1)
            if index["name"] == nil {
                index["name"] = keys.pairs.map { "\($0.key)_\(BSONText.cell($0.value))" }.joined(separator: "_")
            }
            index["key"] = keys
            let r = try await command(["createIndexes": coll, "indexes": [index] as Document], db: db)
            _ = r
            return QueryResult(statement: source, message: L("Index {0} created", index["name"] as? String ?? ""))

        case "dropIndex", "dropIndexes":
            let target: Primitive = arg(0) ?? "*"
            try await command(["dropIndexes": coll, "index": target], db: db)
            return QueryResult(statement: source, message: L("Index dropped"))

        case "getIndexes":
            let (docs, _) = try await cursorCommand(["listIndexes": coll], db: db, limit: maxRows)
            return Self.documentsResult(docs, statement: source, duration: 0)

        case "stats":
            return single(try await command(["collStats": coll], db: db), source)

        case "renameCollection":
            guard let to = arg(0) as? String else { throw DatabaseError(L("renameCollection expects a new name")) }
            var cmd: Document = ["renameCollection": "\(db).\(coll)", "to": "\(db).\(to)"]
            if let d = arg(1) as? Bool { cmd["dropTarget"] = d }
            try await command(cmd, db: "admin")
            return QueryResult(statement: source, message: L("Renamed to {0}", to))

        default:
            throw DatabaseError(L("Unsupported method .{0}()", method))
        }
    }

    public func cancelRunningQuery() async {}

    // MARK: DDL

    public func truncate(_ table: TableRef) async throws {
        try requireWritable()
        try await command(["delete": table.name, "deletes": [["q": Document(), "limit": Int32(0)] as Document] as Document], db: table.database)
    }

    public func drop(_ table: TableRef) async throws {
        try requireWritable()
        try await command(["drop": table.name], db: table.database)
    }

    /// MongoDB creates databases lazily; this creates an initial collection so the database exists.
    public func createDatabase(_ name: String) async throws {
        try await createCollection("default", database: name)
    }

    public func dropDatabase(_ name: String) async throws {
        try requireWritable()
        try await command(["dropDatabase": Int32(1)], db: name)
    }

    public func processList() async throws -> QueryResult {
        let r = try await command(["currentOp": Int32(1)], db: "admin")
        let ops = ((r["inprog"] as? Document)?.values ?? []).compactMap { $0 as? Document }
        let cols = ["opid", "active", "op", "ns", "secs_running", "client", "desc", "command"]
        let rows: [[String?]] = ops.map { op in cols.map { op[$0].map(BSONText.cell) } }
        return QueryResult(statement: "db.currentOp()", columns: cols.map { ResultColumn(name: $0) }, rows: rows)
    }

    public func killProcess(_ id: String) async throws {
        try requireWritable()
        let op: Primitive = Int32(id).map { $0 as Primitive } ?? id
        try await command(["killOp": Int32(1), "op": op], db: "admin")
    }

    // MARK: Backup & Restore

    public func listCollectionMetadata(in database: String) async throws -> [(name: String, type: String, options: Document)] {
        let (docs, _) = try await cursorCommand(["listCollections": Int32(1), "authorizedCollections": true, "nameOnly": false], db: database, limit: 100_000)
        return docs.compactMap { d in
            guard let name = d["name"] as? String else { return nil }
            let type = d["type"] as? String ?? "collection"
            let options = d["options"] as? Document ?? Document()
            return (name: name, type: type, options: options)
        }.sorted { $0.name < $1.name }
    }

    public func listRawIndexes(of collection: String, in database: String) async throws -> [Document] {
        let (docs, _) = try await cursorCommand(["listIndexes": collection], db: database, limit: 10_000)
        return docs
    }

    /// Streams all documents of a collection in batches using server cursors, closing the cursor on completion or cancellation.
    public func iterateDocuments(
        of collection: String,
        in database: String,
        batchSize: Int = 500,
        handler: ([Document]) async throws -> Void
    ) async throws {
        let size = Int32(max(1, min(batchSize, 5000)))
        let reply = try await command(["find": collection, "filter": Document(), "batchSize": size], db: database)
        guard let cursor = reply["cursor"] as? Document else { return }
        var cursorID = Self.cursorID(cursor["id"])
        var batch = ((cursor["firstBatch"] as? Document)?.values ?? []).compactMap { $0 as? Document }
        do {
            if !batch.isEmpty {
                try Task.checkCancellation()
                try await handler(batch)
            }
            while cursorID != 0 {
                try Task.checkCancellation()
                let more = try await command(["getMore": cursorID, "collection": collection, "batchSize": size], db: database)
                guard let c = more["cursor"] as? Document else {
                    cursorID = 0
                    break
                }
                batch = ((c["nextBatch"] as? Document)?.values ?? []).compactMap { $0 as? Document }
                cursorID = Self.cursorID(c["id"])
                if !batch.isEmpty {
                    try await handler(batch)
                }
            }
        } catch {
            if cursorID != 0 {
                _ = try? await command(["killCursors": collection, "cursors": [cursorID] as Document], db: database)
            }
            throw error
        }
    }

    public func restoreCollection(name: String, database: String, options: Document, dropFirst: Bool) async throws {
        try requireWritable()
        if dropFirst {
            _ = try? await command(["drop": name], db: database)
        }
        var cmd: Document = ["create": name]
        for (k, v) in options { cmd[k] = v }
        do {
            _ = try await command(cmd, db: database)
        } catch {
            let msg = error.localizedDescription
            if !msg.contains("NamespaceExists") && !msg.contains("already exists") {
                throw error
            }
        }
    }

    public func restoreIndexes(of collection: String, database: String, indexes: [Document]) async throws {
        try requireWritable()
        var toCreate = Document(isArray: true)
        for idx in indexes {
            if (idx["name"] as? String) == "_id_" { continue }
            var clean = idx
            _ = clean.removeValue(forKey: "v")
            _ = clean.removeValue(forKey: "ns")
            toCreate.append(clean)
        }
        guard !toCreate.values.isEmpty else { return }
        _ = try await command(["createIndexes": collection, "indexes": toCreate], db: database)
    }

    public func insertDocumentBatch(_ docs: [Document], into collection: String, database: String, ordered: Bool = false) async throws -> Int {
        try requireWritable()
        guard !docs.isEmpty else { return 0 }
        var arr = Document(isArray: true)
        for d in docs { arr.append(d) }
        let r = try await command(["insert": collection, "documents": arr, "ordered": ordered], db: database)
        return Self.int(r["n"]) ?? docs.count
    }
}
