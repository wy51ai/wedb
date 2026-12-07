import Foundation

public struct ESRequest: Equatable, Sendable {
    public var method: String
    public var path: String
    public var body: String
    public var source: String

    public init(method: String, path: String, body: String = "", source: String = "") {
        self.method = method
        self.path = path
        self.body = body
        self.source = source
    }
}

public enum ESRequestParser {
    private static let methods: Set<String> = ["GET", "POST", "PUT", "DELETE", "HEAD"]

    /// Parses Kibana DevTools-style HTTP requests (e.g. `GET /index/_search\n{ ... }`).
    public static func parseScript(_ text: String) throws -> [ESRequest] {
        let lines = text.components(separatedBy: .newlines)
        var requests: [ESRequest] = []
        var currentMethod: String?
        var currentPath = ""
        var bodyLines: [String] = []
        var sourceLines: [String] = []

        func flush() {
            guard let m = currentMethod else { return }
            let body = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let src = sourceLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            requests.append(ESRequest(method: m, path: currentPath, body: body, source: src))
            currentMethod = nil
            currentPath = ""
            bodyLines = []
            sourceLines = []
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if currentMethod == nil && (trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("#")) {
                continue
            }
            if let header = parseHeaderLine(trimmed) {
                flush()
                currentMethod = header.method
                currentPath = header.path
                sourceLines = [trimmed]
            } else if currentMethod != nil {
                if !trimmed.hasPrefix("//") && !trimmed.hasPrefix("#") {
                    bodyLines.append(rawLine)
                }
                sourceLines.append(rawLine)
            } else {
                throw DatabaseError(L("Expected an HTTP request such as GET /index/_search"))
            }
        }
        flush()
        return requests
    }

    private static func parseHeaderLine(_ line: String) -> (method: String, path: String)? {
        let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard parts.count == 2 else { return nil }
        let method = parts[0].uppercased()
        guard methods.contains(method) else { return nil }
        var path = String(parts[1]).trimmingCharacters(in: .whitespaces)
        if !path.hasPrefix("/") { path = "/" + path }
        return (method, path)
    }

    public static func isReadOnly(_ req: ESRequest) -> Bool {
        let method = req.method.uppercased()
        if method == "GET" || method == "HEAD" { return true }
        guard method == "POST" else { return false }
        let pathOnly = req.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.path
        let lastSegment = pathOnly.split(separator: "/").last.map { String($0).lowercased() } ?? ""
        return ["_search", "_count", "_msearch", "_explain", "_validate", "_analyze", "_sql", "_eql", "_field_caps", "_terms_enum"].contains(lastSegment)
    }
}

public final class ElasticsearchDriver: DatabaseDriver, @unchecked Sendable {
    public let config: ConnectionConfig
    private let transport: HTTPTransport
    private let stateLock = NSLock()
    private var cachedClusterName: String?

    public init(config: ConnectionConfig) {
        self.config = config
        self.transport = HTTPTransport(sslMode: config.sslMode, timeoutSeconds: config.connectTimeout)
    }

    private func requireWritable() throws {
        if config.readOnly { throw DatabaseError(L("This connection is read-only")) }
    }

    private func makeRequest(method: String, path: String, body: Data? = nil, contentType: String = "application/json") throws -> URLRequest {
        let scheme = config.sslMode == .disable ? "http" : "https"
        let normalizedPath = path.hasPrefix("/") ? path : "/" + path
        guard let url = URL(string: "\(scheme)://\(config.host):\(config.port)\(normalizedPath)") else {
            throw DatabaseError(L("Invalid request path: {0}", path))
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.httpBody = body
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if !config.username.isEmpty || !config.password.isEmpty {
            let creds = Data("\(config.username):\(config.password)".utf8).base64EncodedString()
            req.setValue("Basic \(creds)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func rawRequest(method: String, path: String, body: Data? = nil, contentType: String = "application/json") async throws -> (Data, HTTPURLResponse) {
        let req = try makeRequest(method: method, path: path, body: body, contentType: contentType)
        let (data, http) = try await transport.send(req)
        guard (200..<300).contains(http.statusCode) else {
            throw DatabaseError(Self.formatError(data: data, status: http.statusCode))
        }
        return (data, http)
    }

    private func jsonRequest(method: String, path: String, body: Any? = nil) async throws -> Any {
        let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let (data, _) = try await rawRequest(method: method, path: path, body: bodyData)
        if data.isEmpty { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) ?? String(decoding: data, as: UTF8.self)
    }

    static func formatError(data: Data, status: Int) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = obj["error"] as? [String: Any] {
                let type = err["type"] as? String ?? ""
                let reason = err["reason"] as? String ?? ""
                if !reason.isEmpty { return type.isEmpty ? reason : "\(type): \(reason)" }
            }
            if let errStr = obj["error"] as? String, !errStr.isEmpty { return errStr }
        }
        let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "HTTP \(status)" : raw
    }

    private static func encodedPathComponent(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? s
    }

    // MARK: - Connection & Metadata

    public func connect() async throws {
        _ = try await serverVersion()
    }

    public func disconnect() async {
        transport.invalidate()
    }

    public func cancelRunningQuery() async {}

    public func serverVersion() async throws -> String {
        let obj = try await jsonRequest(method: "GET", path: "/") as? [String: Any] ?? [:]
        if let cluster = obj["cluster_name"] as? String, !cluster.isEmpty {
            stateLock.withLock { cachedClusterName = cluster }
        }
        let ver = obj["version"] as? [String: Any]
        let number = ver?["number"] as? String ?? "?"
        let dist = (ver?["distribution"] as? String)?.lowercased() == "opensearch" ? "OpenSearch" : "Elasticsearch"
        return "\(dist) \(number)"
    }

    public func databases() async throws -> [String] {
        let name = stateLock.withLock({ cachedClusterName }) ?? "Cluster"
        return [name]
    }

    public func schemas(in database: String) async throws -> [String] { [] }

    public func objects(in database: String, schema: String?) async throws -> [DBObject] {
        let raw = try await jsonRequest(method: "GET", path: "/_cat/indices?format=json&s=index")
        guard let list = raw as? [[String: Any]] else { return [] }
        return list.compactMap { item -> DBObject? in
            guard let name = item["index"] as? String, !name.isEmpty else { return nil }
            let health = item["health"] as? String ?? ""
            let status = item["status"] as? String ?? ""
            let docs = (item["docs.count"] as? String).flatMap(Int.init) ?? (item["docs.count"] as? Int)
            let comment = [health, status].filter { !$0.isEmpty }.joined(separator: " · ")
            return DBObject(
                name: name,
                kind: name.hasPrefix(".") ? .systemCollection : .index,
                comment: comment.isEmpty ? nil : comment,
                rowEstimate: docs
            )
        }
    }

    public func structure(of table: TableRef) async throws -> TableStructure {
        let idx = Self.encodedPathComponent(table.name)
        let mappingObj = try await jsonRequest(method: "GET", path: "/\(idx)/_mapping") as? [String: Any] ?? [:]
        let settingsObj = (try? await jsonRequest(method: "GET", path: "/\(idx)/_settings") as? [String: Any]) ?? [:]

        let indexEntry = (mappingObj[table.name] as? [String: Any]) ?? (mappingObj.values.first as? [String: Any]) ?? [:]
        let mappings = indexEntry["mappings"] as? [String: Any] ?? [:]
        let properties = mappings["properties"] as? [String: Any] ?? [:]

        var columns: [ColumnInfo] = [
            ColumnInfo(name: "_id", dataType: "keyword", nullable: false, isPrimaryKey: true),
        ]
        Self.flattenProperties(properties, prefix: "", into: &columns)

        var combined: [String: Any] = ["mappings": mappings]
        if let sEntry = (settingsObj[table.name] as? [String: Any]) ?? (settingsObj.values.first as? [String: Any]),
           let settings = sEntry["settings"] {
            combined["settings"] = settings
        }
        let ddl = Self.prettyJSON(combined) ?? "{}"
        return TableStructure(columns: columns, indexes: [], foreignKeys: [], ddl: ddl)
    }

    static func flattenProperties(_ props: [String: Any], prefix: String, into columns: inout [ColumnInfo]) {
        for key in props.keys.sorted() {
            guard let def = props[key] as? [String: Any] else { continue }
            let path = prefix.isEmpty ? key : "\(prefix).\(key)"
            if let type = def["type"] as? String {
                var extraParts: [String] = []
                if let analyzer = def["analyzer"] as? String { extraParts.append("analyzer: \(analyzer)") }
                if let format = def["format"] as? String { extraParts.append("format: \(format)") }
                if let index = def["index"] as? Bool, !index { extraParts.append("index: false") }
                columns.append(ColumnInfo(name: path, dataType: type, nullable: true, extra: extraParts.joined(separator: " · ")))
            } else if def["properties"] != nil {
                columns.append(ColumnInfo(name: path, dataType: "object", nullable: true))
            }
            if let nested = def["properties"] as? [String: Any] {
                flattenProperties(nested, prefix: path, into: &columns)
            }
            if let fields = def["fields"] as? [String: Any] {
                flattenProperties(fields, prefix: path, into: &columns)
            }
        }
    }

    // MARK: - Search & Data

    static func buildQueryObject(filter: String) throws -> Any {
        let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return ["match_all": [String: Any]()] }
        if trimmed.hasPrefix("{") {
            let obj = try JSONSerialization.jsonObject(with: Data(trimmed.utf8))
            if let dict = obj as? [String: Any], let inner = dict["query"] {
                return inner
            }
            return obj
        }
        return ["query_string": ["query": trimmed]]
    }

    public func fetch(_ table: TableRef, page: PageRequest) async throws -> QueryResult {
        let idx = Self.encodedPathComponent(table.name)
        var body: [String: Any] = [
            "from": page.offset,
            "size": page.limit,
            "query": try Self.buildQueryObject(filter: page.filter),
        ]
        if !page.sort.isEmpty {
            body["sort"] = page.sort.map { s -> [String: Any] in
                [s.column: ["order": s.ascending ? "asc" : "desc"]]
            }
        }
        let bodyText = Self.prettyJSON(body) ?? "{}"
        let statement = "POST /\(table.name)/_search\n\(bodyText)"
        let (raw, elapsed) = try await measure {
            try await self.jsonRequest(method: "POST", path: "/\(idx)/_search", body: body)
        }
        return Self.searchResult(from: raw, statement: statement, duration: elapsed)
    }

    static func searchResult(from raw: Any, statement: String, duration: TimeInterval) -> QueryResult {
        guard let dict = raw as? [String: Any],
              let hitsObj = dict["hits"] as? [String: Any],
              let hits = hitsObj["hits"] as? [[String: Any]] else {
            let text = Self.prettyJSON(raw) ?? String(describing: raw)
            return QueryResult(
                statement: statement,
                columns: [ResultColumn(name: "response", typeName: "json")],
                rows: [[text]],
                duration: duration,
                documents: [text]
            )
        }

        var keys: [String] = ["_id", "_score"]
        var seen: Set<String> = ["_id", "_score"]
        for hit in hits {
            if let src = hit["_source"] as? [String: Any] {
                for k in src.keys.sorted() where seen.insert(k).inserted {
                    keys.append(k)
                }
            }
        }

        var rows: [[String?]] = []
        var documents: [String] = []
        rows.reserveCapacity(hits.count)
        documents.reserveCapacity(hits.count)

        for hit in hits {
            let id = hit["_id"].flatMap(HTTPTransport.jsonCell)
            let score = hit["_score"].flatMap(HTTPTransport.jsonCell)
            let src = hit["_source"] as? [String: Any] ?? [:]
            var row: [String?] = [id, score]
            for k in keys.dropFirst(2) {
                row.append(src[k].flatMap(HTTPTransport.jsonCell))
            }
            rows.append(row)

            var docWithID = src
            if let id { docWithID["_id"] = id }
            documents.append(Self.prettyJSON(docWithID) ?? "{}")
        }

        let columns = keys.map { ResultColumn(name: $0, typeName: $0 == "_score" ? "double" : "") }
        return QueryResult(statement: statement, columns: columns, rows: rows, duration: duration, documents: documents)
    }

    public func count(_ table: TableRef, filter: String) async throws -> Int {
        let idx = Self.encodedPathComponent(table.name)
        let body: [String: Any] = ["query": try Self.buildQueryObject(filter: filter)]
        let raw = try await jsonRequest(method: "POST", path: "/\(idx)/_count", body: body)
        if let dict = raw as? [String: Any], let c = dict["count"] as? Int { return c }
        return 0
    }

    // MARK: - Document CRUD & Index Management

    public func createIndex(_ name: String) async throws {
        try requireWritable()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DatabaseError(L("Index name cannot be empty")) }
        _ = try await jsonRequest(method: "PUT", path: "/\(Self.encodedPathComponent(trimmed))")
    }

    public func insertDocument(_ table: TableRef, text: String) async throws -> String {
        try requireWritable()
        guard let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw DatabaseError(L("Expected a JSON object"))
        }
        var doc = obj
        let idx = Self.encodedPathComponent(table.name)
        if let customID = doc.removeValue(forKey: "_id") as? String, !customID.isEmpty {
            let idEnc = Self.encodedPathComponent(customID)
            _ = try await jsonRequest(method: "PUT", path: "/\(idx)/_doc/\(idEnc)?refresh=wait_for", body: doc)
            return customID
        }
        let reply = try await jsonRequest(method: "POST", path: "/\(idx)/_doc?refresh=wait_for", body: doc) as? [String: Any]
        return reply?["_id"] as? String ?? ""
    }

    public func replaceDocument(_ table: TableRef, original: String, newText: String) async throws {
        try requireWritable()
        guard let origObj = try JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any],
              let id = origObj["_id"] as? String, !id.isEmpty else {
            throw DatabaseError(L("Document has no _id field"))
        }
        guard var doc = try JSONSerialization.jsonObject(with: Data(newText.utf8)) as? [String: Any] else {
            throw DatabaseError(L("Expected a JSON object"))
        }
        doc.removeValue(forKey: "_id")
        let idx = Self.encodedPathComponent(table.name)
        let idEnc = Self.encodedPathComponent(id)
        _ = try await jsonRequest(method: "PUT", path: "/\(idx)/_doc/\(idEnc)?refresh=wait_for", body: doc)
    }

    public func deleteDocuments(_ table: TableRef, documents: [String]) async throws -> Int {
        try requireWritable()
        var ndjson = ""
        var count = 0
        for text in documents {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let id = obj["_id"] as? String, !id.isEmpty else { continue }
            let action: [String: Any] = ["delete": ["_index": table.name, "_id": id]]
            if let line = try? JSONSerialization.data(withJSONObject: action),
               let s = String(data: line, encoding: .utf8) {
                ndjson += s + "\n"
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        _ = try await rawRequest(method: "POST", path: "/_bulk?refresh=wait_for", body: Data(ndjson.utf8), contentType: "application/x-ndjson")
        return count
    }

    // MARK: - DevTools Execution

    public func execute(_ text: String, database: String?, schema: String?, maxRows: Int) async throws -> [QueryResult] {
        let requests = try ESRequestParser.parseScript(text)
        guard !requests.isEmpty else { return [] }
        var results: [QueryResult] = []
        for req in requests {
            if config.readOnly && !ESRequestParser.isReadOnly(req) {
                throw ScriptError(results: results, statement: req.source, underlying: DatabaseError(L("This connection is read-only")))
            }
            do {
                let isNDJSON = req.path.contains("_bulk") || req.path.contains("_msearch")
                var bodyData: Data?
                if !req.body.isEmpty {
                    let payload = isNDJSON && !req.body.hasSuffix("\n") ? req.body + "\n" : req.body
                    bodyData = Data(payload.utf8)
                }
                let contentType = isNDJSON ? "application/x-ndjson" : "application/json"
                let ((data, _), elapsed) = try await measure {
                    try await self.rawRequest(method: req.method, path: req.path, body: bodyData, contentType: contentType)
                }
                if data.isEmpty {
                    results.append(QueryResult(statement: req.source, message: "OK", duration: elapsed))
                } else if let parsed = try? JSONSerialization.jsonObject(with: data) {
                    if let dict = parsed as? [String: Any], dict["hits"] is [String: Any] {
                        var res = Self.searchResult(from: dict, statement: req.source, duration: elapsed)
                        if res.rows.count > maxRows {
                            res.rows = Array(res.rows.prefix(maxRows))
                            res.documents = res.documents.map { Array($0.prefix(maxRows)) }
                            res.isTruncated = true
                        }
                        results.append(res)
                    } else if let arr = parsed as? [[String: Any]], !arr.isEmpty {
                        var keys: [String] = []
                        var seen = Set<String>()
                        for item in arr {
                            for k in item.keys.sorted() where seen.insert(k).inserted { keys.append(k) }
                        }
                        let rows = arr.prefix(maxRows).map { item in keys.map { item[$0].flatMap(HTTPTransport.jsonCell) } }
                        let docs = arr.prefix(maxRows).map { Self.prettyJSON($0) ?? "{}" }
                        results.append(QueryResult(
                            statement: req.source,
                            columns: keys.map { ResultColumn(name: $0) },
                            rows: rows,
                            duration: elapsed,
                            isTruncated: arr.count > maxRows,
                            documents: docs
                        ))
                    } else {
                        let json = Self.prettyJSON(parsed) ?? String(decoding: data, as: UTF8.self)
                        results.append(QueryResult(
                            statement: req.source,
                            columns: [ResultColumn(name: "response", typeName: "json")],
                            rows: [[json]],
                            duration: elapsed,
                            documents: [json]
                        ))
                    }
                } else {
                    let rawText = String(decoding: data, as: UTF8.self)
                    results.append(QueryResult(statement: req.source, columns: [ResultColumn(name: "response", typeName: "text")], rows: [[rawText]], duration: elapsed))
                }
            } catch {
                throw ScriptError(results: results, statement: req.source, underlying: error)
            }
        }
        return results
    }

    // MARK: - DDL & Activity

    public func truncate(_ table: TableRef) async throws {
        try requireWritable()
        let idx = Self.encodedPathComponent(table.name)
        _ = try await jsonRequest(method: "POST", path: "/\(idx)/_delete_by_query?refresh=true", body: ["query": ["match_all": [String: Any]()]])
    }

    public func drop(_ table: TableRef) async throws {
        try requireWritable()
        let idx = Self.encodedPathComponent(table.name)
        _ = try await jsonRequest(method: "DELETE", path: "/\(idx)")
    }

    public func createDatabase(_ name: String) async throws {
        try await createIndex(name)
    }

    public func dropDatabase(_ name: String) async throws {
        throw DatabaseError(L("Drop individual indices from the sidebar instead."))
    }

    public func processList() async throws -> QueryResult {
        let (raw, elapsed) = try await measure {
            try await self.jsonRequest(method: "GET", path: "/_tasks?detailed=true")
        }
        let cols = ["task_id", "node", "action", "running_ms", "description"]
        var rows: [[String?]] = []
        if let dict = raw as? [String: Any], let nodes = dict["nodes"] as? [String: Any] {
            for (_, nodeVal) in nodes {
                guard let nodeDict = nodeVal as? [String: Any] else { continue }
                let nodeName = nodeDict["name"] as? String ?? ""
                let tasks = nodeDict["tasks"] as? [String: Any] ?? [:]
                for (taskID, taskVal) in tasks {
                    guard let t = taskVal as? [String: Any] else { continue }
                    let nanos = (t["running_time_in_nanos"] as? Int64) ?? Int64(t["running_time_in_nanos"] as? Int ?? 0)
                    rows.append([
                        taskID,
                        nodeName,
                        t["action"] as? String,
                        String(nanos / 1_000_000),
                        t["description"] as? String,
                    ])
                }
            }
        }
        return QueryResult(
            statement: "GET /_tasks?detailed=true",
            columns: cols.map { ResultColumn(name: $0) },
            rows: rows,
            duration: elapsed
        )
    }

    public func killProcess(_ id: String) async throws {
        try requireWritable()
        let enc = Self.encodedPathComponent(id)
        _ = try await jsonRequest(method: "POST", path: "/_tasks/\(enc)/_cancel")
    }

    // MARK: - Backup & Restore

    /// Exports index settings (stripped of cluster-generated read-only fields) and mappings.
    public func indexExportDefinition(_ index: String) async throws -> (settings: [String: Any], mappings: [String: Any]) {
        let enc = Self.encodedPathComponent(index)
        let mappingObj = (try? await jsonRequest(method: "GET", path: "/\(enc)/_mapping") as? [String: Any]) ?? [:]
        let settingsObj = (try? await jsonRequest(method: "GET", path: "/\(enc)/_settings") as? [String: Any]) ?? [:]

        let mEntry = (mappingObj[index] as? [String: Any]) ?? (mappingObj.values.first as? [String: Any]) ?? [:]
        let mappings = mEntry["mappings"] as? [String: Any] ?? [:]

        let sEntry = (settingsObj[index] as? [String: Any]) ?? (settingsObj.values.first as? [String: Any]) ?? [:]
        var settings = sEntry["settings"] as? [String: Any] ?? [:]
        if var idxSettings = settings["index"] as? [String: Any] {
            for key in ["uuid", "creation_date", "provided_name", "version", "history", "verified_before_close", "resize"] {
                idxSettings.removeValue(forKey: key)
            }
            settings["index"] = idxSettings
        }
        return (settings, mappings)
    }

    /// Streams all documents of an index using the Scroll API (handles >10,000 docs).
    public func iterateDocuments(
        of index: String,
        batchSize: Int = 500,
        handler: ([(id: String, source: [String: Any])]) async throws -> Void
    ) async throws {
        let enc = Self.encodedPathComponent(index)
        let size = max(1, min(batchSize, 5000))
        let searchBody: [String: Any] = [
            "size": size,
            "sort": ["_doc"],
            "query": ["match_all": [String: Any]()],
        ]
        let firstRaw = try await jsonRequest(method: "POST", path: "/\(enc)/_search?scroll=2m", body: searchBody)
        guard let firstDict = firstRaw as? [String: Any] else { return }
        var scrollID = firstDict["_scroll_id"] as? String

        func extractHits(_ dict: [String: Any]) -> [(id: String, source: [String: Any])] {
            guard let hitsObj = dict["hits"] as? [String: Any],
                  let hits = hitsObj["hits"] as? [[String: Any]] else { return [] }
            return hits.compactMap { hit in
                guard let id = hit["_id"] as? String else { return nil }
                return (id: id, source: hit["_source"] as? [String: Any] ?? [:])
            }
        }

        do {
            var batch = extractHits(firstDict)
            while !batch.isEmpty {
                try Task.checkCancellation()
                try await handler(batch)
                guard let sid = scrollID, !sid.isEmpty else { break }
                let nextRaw = try await jsonRequest(method: "POST", path: "/_search/scroll", body: ["scroll": "2m", "scroll_id": sid])
                guard let nextDict = nextRaw as? [String: Any] else { break }
                if let updated = nextDict["_scroll_id"] as? String { scrollID = updated }
                batch = extractHits(nextDict)
            }
        } catch {
            if let sid = scrollID, !sid.isEmpty {
                _ = try? await jsonRequest(method: "DELETE", path: "/_search/scroll", body: ["scroll_id": [sid]])
            }
            throw error
        }
        if let sid = scrollID, !sid.isEmpty {
            _ = try? await jsonRequest(method: "DELETE", path: "/_search/scroll", body: ["scroll_id": [sid]])
        }
    }

    public func restoreIndex(_ index: String, settings: [String: Any], mappings: [String: Any], dropFirst: Bool) async throws {
        try requireWritable()
        let enc = Self.encodedPathComponent(index)
        if dropFirst {
            _ = try? await rawRequest(method: "DELETE", path: "/\(enc)")
        }
        var body: [String: Any] = [:]
        if !settings.isEmpty { body["settings"] = settings }
        if !mappings.isEmpty { body["mappings"] = mappings }
        do {
            _ = try await jsonRequest(method: "PUT", path: "/\(enc)", body: body.isEmpty ? nil : body)
        } catch {
            let msg = error.localizedDescription.lowercased()
            if !msg.contains("resource_already_exists_exception") && !msg.contains("already exists") {
                throw error
            }
        }
    }

    public func bulkIndex(into index: String, docs: [(id: String?, source: [String: Any])]) async throws -> Int {
        try requireWritable()
        guard !docs.isEmpty else { return 0 }
        var lines: [String] = []
        lines.reserveCapacity(docs.count * 2)
        for doc in docs {
            var meta: [String: Any] = ["_index": index]
            if let id = doc.id, !id.isEmpty { meta["_id"] = id }
            let actionData = try JSONSerialization.data(withJSONObject: ["index": meta], options: [.withoutEscapingSlashes])
            let sourceData = try JSONSerialization.data(withJSONObject: doc.source, options: [.withoutEscapingSlashes])
            if let a = String(data: actionData, encoding: .utf8), let s = String(data: sourceData, encoding: .utf8) {
                lines.append(a)
                lines.append(s)
            }
        }
        let payload = lines.joined(separator: "\n") + "\n"
        let (data, _) = try await rawRequest(method: "POST", path: "/_bulk?refresh=false", body: Data(payload.utf8), contentType: "application/x-ndjson")
        if let resp = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (resp["errors"] as? Bool) == true,
           let items = resp["items"] as? [[String: Any]] {
            for item in items {
                if let entry = item["index"] as? [String: Any], let err = entry["error"] as? [String: Any] {
                    let reason = err["reason"] as? String ?? L("Bulk index error")
                    throw DatabaseError(reason)
                }
            }
        }
        return docs.count
    }

    static func prettyJSON(_ obj: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
