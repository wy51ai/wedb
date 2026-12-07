import AppKit
import Foundation
import Observation
import WeDBCore

enum Prefs {
    static var pageSize: Int { max(10, UserDefaults.standard.integer(forKey: "pageSize").nonZero ?? 200) }
    static var maxResultRows: Int { max(100, UserDefaults.standard.integer(forKey: "maxResultRows").nonZero ?? 5000) }
    static var confirmDangerous: Bool { UserDefaults.standard.object(forKey: "confirmDangerous") as? Bool ?? true }
}

extension Int {
    var nonZero: Int? { self == 0 ? nil : self }
}

// MARK: - App

struct AppAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
}

struct ConfirmRequest: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var actionTitle: String
    var action: () -> Void
}

struct TextPromptRequest: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var fields: [String]
    var initialValues: [String] = []
    var actionTitle: String
    var action: ([String]) -> Void
}

struct CreateTableRequest: Identifiable {
    let id = UUID()
    var session: ConnectionSession
    var database: String
    var schema: String?
}

struct CreateRedisKeyRequest: Identifiable {
    let id = UUID()
    var session: ConnectionSession
    var database: String
}

struct EditorRequest: Identifiable {
    let id = UUID()
    var config: ConnectionConfig
    var isNew: Bool
}

@MainActor
@Observable
final class AppModel {
    let store = ConnectionStore()
    let history = QueryHistory()
    var sessions: [UUID: ConnectionSession] = [:]
    var selectedConnectionID: UUID?
    var editorRequest: EditorRequest?
    var passwordPrompt: ConnectionConfig?
    var alert: AppAlert?
    var confirm: ConfirmRequest?
    var textPrompt: TextPromptRequest?
    var createTableRequest: CreateTableRequest?
    var createRedisKeyRequest: CreateRedisKeyRequest?
    var backupRequest: BackupRequest?
    var restoreRequest: RestoreRequest?
    var showHistory = false

    var selectedSession: ConnectionSession? {
        selectedConnectionID.flatMap { sessions[$0] }
    }

    func session(for config: ConnectionConfig) -> ConnectionSession {
        if let s = sessions[config.id] { return s }
        let s = ConnectionSession(config: store.withPassword(config), app: self)
        sessions[config.id] = s
        return s
    }

    func select(_ id: UUID) {
        selectedConnectionID = id
    }

    func open(_ config: ConnectionConfig) {
        selectedConnectionID = config.id
        let s = session(for: config)
        if case .connected = s.status { return }
        if case .connecting = s.status { return }
        let full = store.withPassword(config)
        if !full.savePassword && s.config.password.isEmpty && !full.username.isEmpty {
            passwordPrompt = full
            return
        }
        s.update(config: full)
        Task { await s.connect() }
    }

    func connect(_ config: ConnectionConfig, password: String) {
        var c = store.withPassword(config)
        c.password = password
        let s = session(for: c)
        s.update(config: c)
        selectedConnectionID = c.id
        Task { await s.connect() }
    }

    func disconnect(_ id: UUID) {
        guard let s = sessions[id] else { return }
        Task { await s.disconnect() }
    }

    func close(_ id: UUID) {
        guard let s = sessions.removeValue(forKey: id) else { return }
        Task { await s.disconnect() }
    }

    func configSaved(_ config: ConnectionConfig) {
        store.save(config)
        if let s = sessions[config.id] {
            let wasConnected = s.isConnected
            s.update(config: store.withPassword(config).with(password: config.password))
            if wasConnected {
                Task {
                    await s.disconnect()
                    await s.connect()
                }
            }
        }
    }

    func delete(_ config: ConnectionConfig) {
        confirm = ConfirmRequest(title: L("Delete “{0}”?", config.displayName), message: L("The saved connection and its stored password will be removed."), actionTitle: L("Delete")) { [weak self] in
            guard let self else { return }
            self.close(config.id)
            self.store.delete(config.id)
            if self.selectedConnectionID == config.id { self.selectedConnectionID = nil }
        }
    }

    func newConnection(kind: DatabaseKind = .postgres) {
        editorRequest = EditorRequest(config: ConnectionConfig(kind: kind), isNew: true)
    }

    func edit(_ config: ConnectionConfig) {
        editorRequest = EditorRequest(config: store.withPassword(config), isNew: false)
    }

    func show(error: Error, title: String = L("Error")) {
        alert = AppAlert(title: title, message: error.localizedDescription)
    }

    /// Runs `action` directly or after confirmation, depending on preferences.
    func confirmIfNeeded(title: String, message: String, actionTitle: String, action: @escaping () -> Void) {
        guard Prefs.confirmDangerous else {
            action()
            return
        }
        confirm = ConfirmRequest(title: title, message: message, actionTitle: actionTitle, action: action)
    }
}

extension ConnectionConfig {
    func with(password: String) -> ConnectionConfig {
        var c = self
        c.password = password
        return c
    }
}

// MARK: - Session

@MainActor
@Observable
final class TreeNode: Identifiable {
    enum Kind {
        case database(String)
        case schema(database: String, schema: String)
        case object(TableRef, DBObject)
    }

    let id: String
    let kind: Kind
    var children: [TreeNode]?
    var isExpanded = false
    var isLoading = false
    var error: String?

    init(id: String, kind: Kind) {
        self.id = id
        self.kind = kind
    }

    var title: String {
        switch kind {
        case .database(let n): return n
        case .schema(_, let s): return s
        case .object(_, let o): return o.name
        }
    }

    var isLeaf: Bool {
        if case .object = kind { return true }
        return false
    }
}

@MainActor
@Observable
final class ConnectionSession: Identifiable {
    enum Status: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    let id: UUID
    private(set) var config: ConnectionConfig
    private(set) var driver: DatabaseDriver
    weak var app: AppModel?
    var status: Status = .disconnected
    var serverVersion = ""
    var databases: [TreeNode] = []
    var databasesError: String?
    var tabs: [WorkspaceTab] = []
    var selectedTabID: UUID?
    var objectFilter = ""
    private var completionCache: [String: [String]] = [:]

    init(config: ConnectionConfig, app: AppModel) {
        id = config.id
        self.config = config
        self.app = app
        driver = DriverFactory.make(config)
    }

    var isConnected: Bool { status == .connected }
    var kind: DatabaseKind { config.kind }
    var sqlDriver: SQLDatabaseDriver? { driver as? SQLDatabaseDriver }
    var mongoDriver: MongoDriver? { driver as? MongoDriver }
    var redisDriver: RedisDriver? { driver as? RedisDriver }
    var esDriver: ElasticsearchDriver? { driver as? ElasticsearchDriver }

    func update(config: ConnectionConfig) {
        self.config = config
        driver = DriverFactory.make(config)
        completionCache = [:]
    }

    func connect() async {
        status = .connecting
        do {
            try await driver.connect()
            serverVersion = (try? await driver.serverVersion()) ?? ""
            status = .connected
            await reloadDatabases()
            if tabs.isEmpty { openQuery() }
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func disconnect() async {
        await driver.disconnect()
        status = .disconnected
        databases = []
    }

    func reconnect() async {
        await driver.disconnect()
        driver = DriverFactory.make(config)
        await connect()
    }

    var defaultDatabase: String? {
        if kind == .redis {
            if let idx = RedisDriver.parseDBIndex(config.database) { return "db\(idx)" }
            return databases.first?.title ?? "db0"
        }
        if kind == .sqlite { return databases.first?.title ?? "main" }
        if kind == .elasticsearch { return databases.first?.title }
        if !config.database.isEmpty { return config.database }
        if kind == .postgres { return "postgres" }
        if kind == .clickhouse { return "default" }
        return databases.first.map(\.title)
    }

    var databaseNames: [String] { databases.map(\.title) }

    func reloadDatabases() async {
        do {
            let names = try await driver.databases()
            let expanded = Set(databases.filter(\.isExpanded).map(\.id))
            databases = names.map { name in
                let node = TreeNode(id: "db:\(name)", kind: .database(name))
                let autoExpand = name == config.database
                    || (kind == .sqlite && name == "main")
                    || (kind == .elasticsearch && names.count == 1)
                    || (kind == .redis && name == "db\(RedisDriver.parseDBIndex(config.database) ?? 0)")
                if expanded.contains(node.id) || (expanded.isEmpty && autoExpand) {
                    node.isExpanded = true
                    Task { await self.loadChildren(node) }
                }
                return node
            }
            databasesError = nil
        } catch {
            databasesError = error.localizedDescription
        }
    }

    func loadChildren(_ node: TreeNode, force: Bool = false) async {
        if node.children != nil && !force { return }
        if node.isLoading { return }
        node.isLoading = true
        defer { node.isLoading = false }
        do {
            switch node.kind {
            case .database(let db):
                if kind == .postgres {
                    let schemas = try await driver.schemas(in: db)
                    let previouslyExpanded = Set((node.children ?? []).filter(\.isExpanded).map(\.id))
                    node.children = schemas.map { s in
                        let child = TreeNode(id: "schema:\(db).\(s)", kind: .schema(database: db, schema: s))
                        if previouslyExpanded.contains(child.id) || (previouslyExpanded.isEmpty && s == "public") {
                            child.isExpanded = true
                            Task { await self.loadChildren(child) }
                        }
                        return child
                    }
                } else {
                    node.children = try await objectNodes(db: db, schema: nil)
                }
            case .schema(let db, let schema):
                node.children = try await objectNodes(db: db, schema: schema)
            case .object:
                break
            }
            node.error = nil
        } catch {
            node.error = error.localizedDescription
            node.children = []
        }
    }

    private func objectNodes(db: String, schema: String?) async throws -> [TreeNode] {
        let objects = try await driver.objects(in: db, schema: schema)
        completionCache[db + "." + (schema ?? "")] = objects.map(\.name)
        let order: (DBObject) -> Int = { o in
            switch o.kind {
            case .table, .collection, .index, .key: return 0
            case .view, .materializedView: return 1
            case .systemCollection: return 2
            }
        }
        return objects.sorted { (order($0), $0.name) < (order($1), $1.name) }.map { o in
            let ref = TableRef(database: db, schema: schema, name: o.name, kind: o.kind)
            return TreeNode(id: "obj:\(db).\(schema ?? "").\(o.name)", kind: .object(ref, o))
        }
    }

    func refresh(_ node: TreeNode) {
        Task { await loadChildren(node, force: true) }
    }

    func completionWords(database: String?, schema: String?) -> [String] {
        let db = database ?? defaultDatabase ?? ""
        if let cached = completionCache[db + "." + (schema ?? (kind == .postgres ? "public" : ""))] { return cached }
        let key = db + "." + (schema ?? (kind == .postgres ? "public" : ""))
        Task {
            if let objs = try? await driver.objects(in: db, schema: kind == .postgres ? (schema ?? "public") : nil) {
                completionCache[key] = objs.map(\.name)
            }
        }
        return []
    }

    // MARK: Tabs

    var selectedTab: WorkspaceTab? { tabs.first { $0.id == selectedTabID } }

    func add(_ tab: WorkspaceTab) {
        tabs.append(tab)
        selectedTabID = tab.id
    }

    func openTable(_ ref: TableRef, mode: TableDataModel.Mode = .data) {
        if let existing = tabs.first(where: { $0.tableRef == ref }) {
            selectedTabID = existing.id
            if case .table(let m) = existing.content { m.mode = mode }
            return
        }
        let model = TableDataModel(session: self, ref: ref)
        model.mode = mode
        add(WorkspaceTab(content: .table(model)))
        model.reload()
    }

    @discardableResult
    func openQuery(database: String? = nil, schema: String? = nil, text: String = "") -> QueryTabModel {
        let n = tabs.filter { if case .query = $0.content { return true } else { return false } }.count + 1
        let model = QueryTabModel(session: self, database: database ?? defaultDatabase, schema: schema ?? (kind == .postgres ? "public" : nil))
        model.text = text
        model.number = n
        add(WorkspaceTab(content: .query(model)))
        return model
    }

    func openProcesses() {
        if let existing = tabs.first(where: { if case .processes = $0.content { return true } else { return false } }) {
            selectedTabID = existing.id
            return
        }
        let m = ProcessListModel(session: self)
        add(WorkspaceTab(content: .processes(m)))
        m.load()
    }

    func closeTab(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[idx]
        let closeIt = { [weak self] in
            guard let self, let idx = self.tabs.firstIndex(where: { $0.id == id }) else { return }
            self.tabs.remove(at: idx)
            if self.selectedTabID == id {
                self.selectedTabID = self.tabs.isEmpty ? nil : self.tabs[min(idx, self.tabs.count - 1)].id
            }
        }
        if tab.hasUnsavedChanges {
            app?.confirm = ConfirmRequest(title: L("Close “{0}”?", tab.title), message: L("It has uncommitted changes that will be lost."), actionTitle: L("Close")) { closeIt() }
        } else {
            closeIt()
        }
    }

    // MARK: Object actions

    func dropObject(_ ref: TableRef) {
        app?.confirmIfNeeded(title: L("Drop {0} “{1}”?", ref.kind.displayName.lowercased(), ref.displayName), message: L("This permanently deletes it and all its data."), actionTitle: L("Drop")) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    try await self.driver.drop(ref)
                    self.tabs.filter { $0.tableRef == ref }.forEach { self.closeTab($0.id) }
                    if let node = self.parentNode(of: ref) { await self.loadChildren(node, force: true) }
                } catch { self.app?.show(error: error) }
            }
        }
    }

    func truncate(_ ref: TableRef) {
        app?.confirmIfNeeded(title: L("Empty “{0}”?", ref.displayName), message: L("All rows/documents will be deleted."), actionTitle: kind == .mongodb ? L("Delete All") : L("Truncate")) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    try await self.driver.truncate(ref)
                    for tab in self.tabs where tab.tableRef == ref {
                        if case .table(let m) = tab.content { m.reload() }
                    }
                } catch { self.app?.show(error: error) }
            }
        }
    }

    func parentNode(of ref: TableRef) -> TreeNode? {
        guard let dbNode = databases.first(where: { $0.title == ref.database }) else { return nil }
        if kind == .postgres {
            return dbNode.children?.first { if case .schema(_, let s) = $0.kind { return s == ref.schema } else { return false } }
        }
        return dbNode
    }

    func createDatabase() {
        let fields = kind == .mongodb ? [L("Database name"), L("First collection name")] : [L("Database name")]
        app?.textPrompt = TextPromptRequest(title: L("New Database"), message: kind == .mongodb ? L("MongoDB creates a database together with its first collection.") : "", fields: fields, actionTitle: L("Create")) { [weak self] values in
            guard let self, let name = values.first?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return }
            Task {
                do {
                    if let mongo = self.mongoDriver {
                        let coll = values.count > 1 && !values[1].isEmpty ? values[1] : "default"
                        try await mongo.createCollection(coll, database: name)
                    } else {
                        try await self.driver.createDatabase(name)
                    }
                    await self.reloadDatabases()
                } catch { self.app?.show(error: error) }
            }
        }
    }

    func createCollection(in database: String) {
        app?.textPrompt = TextPromptRequest(title: L("New Collection"), message: L("Database: {0}", database), fields: [L("Collection name")], actionTitle: L("Create")) { [weak self] values in
            guard let self, let mongo = self.mongoDriver, let name = values.first, !name.isEmpty else { return }
            Task {
                do {
                    try await mongo.createCollection(name, database: database)
                    if let node = self.databases.first(where: { $0.title == database }) { await self.loadChildren(node, force: true) }
                } catch { self.app?.show(error: error) }
            }
        }
    }

    func dropDatabase(_ name: String) {
        app?.confirmIfNeeded(title: L("Drop database “{0}”?", name), message: L("This permanently deletes the database and everything in it."), actionTitle: L("Drop Database")) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    try await self.driver.dropDatabase(name)
                    await self.reloadDatabases()
                } catch { self.app?.show(error: error) }
            }
        }
    }

    func createTable(in database: String, schema: String?) {
        app?.createTableRequest = CreateTableRequest(session: self, database: database, schema: schema)
    }

    func openBackup(database: String? = nil, schema: String? = nil, object: DBObject? = nil) {
        let db = database ?? defaultDatabase ?? databaseNames.first ?? ""
        app?.backupRequest = BackupRequest(session: self, initialDatabase: db, initialSchema: schema, preselectedObject: object)
    }

    func openRestore(database: String? = nil, schema: String? = nil) {
        guard !config.readOnly else {
            app?.show(error: DatabaseError(L("This connection is read-only")))
            return
        }
        let db = database ?? defaultDatabase ?? databaseNames.first ?? ""
        app?.restoreRequest = RestoreRequest(session: self, initialDatabase: db, initialSchema: schema)
    }

    func executeCreateTable(_ draft: TableDraft, database: String, schema: String?) async throws {
        guard let sql = sqlDriver else { return }
        let stmts = SQLSchemaBuilder.createTable(draft, database: database, schema: schema, dialect: sql.dialect)
        guard !stmts.isEmpty else { return }
        try await sql.applyDDL(stmts, database: database)
        let ref = TableRef(database: database, schema: schema, name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines), kind: .table)
        if let parent = parentNode(of: ref) {
            await loadChildren(parent, force: true)
        } else {
            await reloadDatabases()
        }
        openTable(ref, mode: .structure)
    }

    func createSchema(in database: String) {
        guard let sql = sqlDriver, sql.dialect == .postgres else { return }
        app?.textPrompt = TextPromptRequest(title: L("New Schema"), message: L("Database: {0}", database), fields: [L("Schema name")], actionTitle: L("Create")) { [weak self] values in
            guard let self, let name = values.first?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
            Task {
                do {
                    let stmts = SQLSchemaBuilder.createSchema(name, dialect: .postgres)
                    try await sql.applyDDL(stmts, database: database)
                    if let node = self.databases.first(where: { $0.title == database }) {
                        await self.loadChildren(node, force: true)
                    }
                } catch { self.app?.show(error: error) }
            }
        }
    }

    func dropSchema(_ schema: String, in database: String) {
        guard let sql = sqlDriver, sql.dialect == .postgres else { return }
        app?.confirmIfNeeded(title: L("Drop schema “{0}”?", schema), message: L("This permanently deletes the schema (it must be empty)."), actionTitle: L("Drop Schema")) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    let stmts = SQLSchemaBuilder.dropSchema(schema, dialect: .postgres)
                    try await sql.applyDDL(stmts, database: database)
                    self.tabs.filter { $0.tableRef?.database == database && $0.tableRef?.schema == schema }.forEach { self.closeTab($0.id) }
                    if let node = self.databases.first(where: { $0.title == database }) {
                        await self.loadChildren(node, force: true)
                    }
                } catch { self.app?.show(error: error) }
            }
        }
    }

    func renameObject(_ ref: TableRef) {
        app?.textPrompt = TextPromptRequest(
            title: L("Rename “{0}”", ref.name),
            message: "",
            fields: [L("New name")],
            initialValues: [ref.name],
            actionTitle: L("Rename")
        ) { [weak self] values in
            guard let self, let newName = values.first?.trimmingCharacters(in: .whitespacesAndNewlines), !newName.isEmpty, newName != ref.name else { return }
            Task {
                do {
                    if let sql = self.sqlDriver {
                        let stmts = SQLSchemaBuilder.renameObject(ref, to: newName, dialect: sql.dialect)
                        try await sql.applyDDL(stmts, database: ref.database)
                    } else if let mongo = self.mongoDriver {
                        try await mongo.renameCollection(ref, to: newName)
                    } else if let redis = self.redisDriver {
                        try await redis.renameKey(ref, to: newName)
                    }
                    let newRef = TableRef(database: ref.database, schema: ref.schema, name: newName, kind: ref.kind)
                    var reopenMode: TableDataModel.Mode?
                    for tab in self.tabs where tab.tableRef == ref {
                        if case .table(let m) = tab.content { reopenMode = m.mode }
                        self.tabs.removeAll { $0.id == tab.id }
                    }
                    if let parent = self.parentNode(of: ref) {
                        await self.loadChildren(parent, force: true)
                    }
                    if let reopenMode {
                        self.openTable(newRef, mode: reopenMode)
                    }
                } catch { self.app?.show(error: error) }
            }
        }
    }

    func siblingTableNames(for ref: TableRef) -> [String] {
        if let parent = parentNode(of: ref), let children = parent.children {
            return children.compactMap {
                if case .object(let r, _) = $0.kind, r.kind == .table { return r.name }
                return nil
            }
        }
        return completionWords(database: ref.database, schema: ref.schema)
    }

    func createIndex() {
        guard let es = esDriver else { return }
        app?.textPrompt = TextPromptRequest(title: L("New Index"), message: "", fields: [L("Index name")], actionTitle: L("Create")) { [weak self] values in
            guard let self, let name = values.first?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
            Task {
                do {
                    try await es.createIndex(name)
                    if let first = self.databases.first { await self.loadChildren(first, force: true) }
                } catch { self.app?.show(error: error) }
            }
        }
    }

    func createRedisKey(in database: String) {
        app?.createRedisKeyRequest = CreateRedisKeyRequest(session: self, database: database)
    }

    func executeCreateRedisKey(database: String, key: String, type: String, value: String, field: String, score: Double, ttl: Int?) async throws {
        guard let redis = redisDriver else { return }
        try await redis.createKey(database: database, key: key, type: type, value: value, field: field, score: score, ttl: ttl)
        if let node = databases.first(where: { $0.title == database }) {
            await loadChildren(node, force: true)
        }
        let ref = TableRef(database: database, schema: nil, name: key.trimmingCharacters(in: .whitespacesAndNewlines), kind: .key)
        openTable(ref, mode: .data)
    }

    func selectTemplate(_ ref: TableRef) -> String {
        if let sql = sqlDriver {
            return "SELECT * FROM \(sql.dialect.qualifiedName(ref)) LIMIT 100;"
        }
        if kind == .redis {
            let q = RedisCommandParser.quoteArg(ref.name)
            return "TYPE \(q)\nTTL \(q)\nGET \(q)"
        }
        if kind == .elasticsearch {
            return "GET /\(ref.name)/_search\n{\n  \"query\": { \"match_all\": {} },\n  \"size\": 20\n}"
        }
        return "db.getCollection(\(BSONText.quote(ref.name))).find({}).limit(100)"
    }
}

// MARK: - Tabs

@MainActor
@Observable
final class WorkspaceTab: Identifiable {
    enum Content {
        case table(TableDataModel)
        case query(QueryTabModel)
        case processes(ProcessListModel)
    }

    let id = UUID()
    let content: Content

    init(content: Content) {
        self.content = content
    }

    var title: String {
        switch content {
        case .table(let m): return m.ref.name
        case .query(let m): return m.title + (m.isDirty ? " •" : "")
        case .processes: return L("Server Activity")
        }
    }

    var icon: String {
        switch content {
        case .table(let m):
            switch m.ref.kind {
            case .view, .materializedView: return "eye"
            case .table: return "tablecells"
            case .index: return "magnifyingglass.circle"
            case .key: return "key.horizontal"
            default: return "doc.on.doc"
            }
        case .query: return "terminal"
        case .processes: return "waveform.path.ecg"
        }
    }

    var tableRef: TableRef? {
        if case .table(let m) = content { return m.ref }
        return nil
    }

    var hasUnsavedChanges: Bool {
        if case .table(let m) = content { return m.hasChanges }
        return false
    }
}

// MARK: - Table data

@MainActor
@Observable
final class TableDataModel {
    enum Mode: String, CaseIterable, Identifiable {
        case data = "Data"
        case structure = "Structure"
        case ddl = "DDL"
        var id: String { rawValue }
    }

    weak var session: ConnectionSession?
    let ref: TableRef
    var mode: Mode = .data {
        didSet { if mode != .data && structure == nil { loadStructure() } }
    }

    var result: QueryResult?
    var structure: TableStructure?
    var structureError: String?
    var isLoading = false
    var error: String?

    var offset = 0
    var pageSize = Prefs.pageSize
    var filterText = ""
    var appliedFilter = ""
    var projectionText = ""
    var sort: [SortKey] = []
    var totalCount: Int?
    var isCounting = false

    var edits: [Int: [Int: String?]] = [:]
    var deleted: Set<Int> = []
    var inserted: [[String?]] = []
    var selection: IndexSet = []
    var commitError: String?
    var dataVersion = 0

    private var loadTask: Task<Void, Never>?

    init(session: ConnectionSession, ref: TableRef) {
        self.session = session
        self.ref = ref
    }

    var isMongo: Bool { session?.kind == .mongodb }
    var isRedis: Bool { session?.kind == .redis }
    var isElasticsearch: Bool { session?.kind == .elasticsearch }
    var isSQL: Bool { session?.kind.isSQL == true }
    var isDocumentStore: Bool { isMongo || isElasticsearch }
    var columns: [ResultColumn] { result?.columns ?? [] }
    var baseRowCount: Int { result?.rows.count ?? 0 }
    var displayRowCount: Int { baseRowCount + inserted.count }
    var hasChanges: Bool { !edits.isEmpty || !deleted.isEmpty || !inserted.isEmpty }
    var changeCount: Int { edits.values.reduce(0) { $0 + $1.count } + deleted.count + inserted.count }

    var primaryKey: [String] { structure?.primaryKey ?? [] }

    var readOnlyReason: String? {
        guard let session else { return L("Disconnected") }
        if session.config.readOnly { return L("Read-only connection") }
        if ref.kind.isView || ref.kind == .systemCollection { return L("Views are read-only") }
        if isMongo || isElasticsearch || isRedis { return nil }
        if structure == nil { return L("Loading structure…") }
        if primaryKey.isEmpty { return L("Table has no primary key") }
        if !primaryKey.allSatisfy({ pk in columns.contains { $0.name == pk } }) { return L("Primary key is not in the result") }
        return nil
    }

    var canEdit: Bool { readOnlyReason == nil }

    var canEditStructure: Bool {
        guard let session else { return false }
        if isRedis || isElasticsearch { return false }
        return !session.config.readOnly && !ref.kind.isView && ref.kind != .systemCollection
    }

    func applyStructureDDL(_ statements: [String]) async throws {
        guard let sql = session?.sqlDriver, !statements.isEmpty else { return }
        try await sql.applyDDL(statements, database: ref.database)
        structure = try await sql.structure(of: ref)
        structureError = nil
        load()
        loadCount()
    }

    func dropColumn(_ column: ColumnInfo) {
        guard let session, let sql = session.sqlDriver, canEditStructure else { return }
        session.app?.confirmIfNeeded(
            title: L("Drop column “{0}”?", column.name),
            message: L("This permanently deletes the column and all data in it."),
            actionTitle: L("Drop")
        ) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    let stmts = SQLSchemaBuilder.dropColumn(column.name, table: self.ref, dialect: sql.dialect)
                    try await self.applyStructureDDL(stmts)
                } catch {
                    session.app?.show(error: error)
                }
            }
        }
    }

    func dropIndex(_ index: IndexInfo) {
        guard let session, canEditStructure else { return }
        session.app?.confirmIfNeeded(
            title: L("Drop index “{0}”?", index.name),
            message: L("This deletes the index from “{0}”.", ref.displayName),
            actionTitle: L("Drop")
        ) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    if let sql = session.sqlDriver {
                        let stmts = SQLSchemaBuilder.dropIndex(index, table: self.ref, dialect: sql.dialect)
                        try await self.applyStructureDDL(stmts)
                    } else if let mongo = session.mongoDriver {
                        try await mongo.dropIndex(self.ref, name: index.name)
                        self.structure = try await mongo.structure(of: self.ref)
                        self.structureError = nil
                    }
                } catch {
                    session.app?.show(error: error)
                }
            }
        }
    }

    func dropForeignKey(_ fk: ForeignKeyInfo) {
        guard let session, let sql = session.sqlDriver, canEditStructure else { return }
        session.app?.confirmIfNeeded(
            title: L("Drop foreign key “{0}”?", fk.name),
            message: L("This removes the foreign key constraint from “{0}”.", ref.displayName),
            actionTitle: L("Drop")
        ) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    let stmts = SQLSchemaBuilder.dropForeignKey(fk, table: self.ref, dialect: sql.dialect)
                    try await self.applyStructureDDL(stmts)
                } catch {
                    session.app?.show(error: error)
                }
            }
        }
    }

    func addMongoIndex(keys: [MongoIndexKeyDraft], name: String, unique: Bool) async throws {
        guard let mongo = session?.mongoDriver else { return }
        try await mongo.createIndex(ref, keys: keys, name: name, unique: unique)
        structure = try await mongo.structure(of: ref)
        structureError = nil
    }

    func value(row: Int, column: Int) -> String? {
        if row >= baseRowCount {
            let r = inserted[row - baseRowCount]
            return column < r.count ? r[column] : nil
        }
        if let rowEdits = edits[row], let v = rowEdits[column] { return v }
        return result?.rows[row][column]
    }

    func isEdited(row: Int, column: Int) -> Bool {
        row >= baseRowCount || edits[row]?[column] != nil
    }

    func reload(resetPage: Bool = false) {
        if resetPage { offset = 0 }
        if structure == nil { loadStructure() }
        load()
        loadCount()
    }

    func load() {
        guard let session else { return }
        loadTask?.cancel()
        isLoading = true
        error = nil
        let driver = session.driver
        let ref = self.ref
        let isSQL = self.isSQL
        loadTask = Task {
            do {
                if self.structure == nil && isSQL {
                    // Needed for a stable default order (primary key) and for editing.
                    if let s = try? await driver.structure(of: ref) { self.structure = s }
                }
                var effectiveSort = self.sort
                if effectiveSort.isEmpty && isSQL {
                    effectiveSort = self.primaryKey.map { SortKey(column: $0, ascending: true) }
                }
                let page = PageRequest(offset: self.offset, limit: self.pageSize, filter: self.appliedFilter, sort: effectiveSort, projection: self.projectionText)
                let r = try await driver.fetch(ref, page: page)
                guard !Task.isCancelled else { return }
                self.result = r
                self.discardChanges()
                self.selection = []
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            self.isLoading = false
        }
    }

    func loadCount() {
        guard let session else { return }
        isCounting = true
        let driver = session.driver
        let ref = self.ref
        let filter = appliedFilter
        Task {
            self.totalCount = try? await driver.count(ref, filter: filter)
            self.isCounting = false
        }
    }

    func loadStructure() {
        guard let session else { return }
        let driver = session.driver
        let ref = self.ref
        Task {
            do {
                self.structure = try await driver.structure(of: ref)
                self.structureError = nil
            } catch {
                self.structureError = error.localizedDescription
            }
        }
    }

    func applyFilter() {
        appliedFilter = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        offset = 0
        totalCount = nil
        load()
        loadCount()
    }

    func clearFilter() {
        filterText = ""
        projectionText = ""
        applyFilter()
    }

    func toggleSort(_ column: String) {
        if let idx = sort.firstIndex(where: { $0.column == column }) {
            if sort[idx].ascending { sort[idx].ascending = false } else { sort.remove(at: idx) }
        } else {
            sort = [SortKey(column: column, ascending: true)]
        }
        offset = 0
        load()
    }

    var canGoBack: Bool { offset > 0 }
    var canGoForward: Bool {
        if let totalCount { return offset + pageSize < totalCount }
        return baseRowCount >= pageSize
    }

    func nextPage() { offset += pageSize; load() }
    func previousPage() { offset = max(0, offset - pageSize); load() }
    func firstPage() { offset = 0; load() }
    func lastPage() {
        guard let totalCount, totalCount > 0 else { return }
        offset = ((totalCount - 1) / pageSize) * pageSize
        load()
    }

    var pageDescription: String {
        let start = baseRowCount == 0 ? 0 : offset + 1
        let end = offset + baseRowCount
        if let totalCount { return L("{0}–{1} of {2}", start, end, totalCount) }
        return isCounting ? L("{0}–{1} of …", start, end) : "\(start)–\(end)"
    }

    // MARK: Editing

    func setValue(_ value: String?, row: Int, column: Int) {
        guard canEdit else { return }
        if row >= baseRowCount {
            inserted[row - baseRowCount][column] = value
            markDefaultOverridden(row: row, column: column)
        } else {
            let original = result?.rows[row][column]
            if value == original {
                edits[row]?[column] = nil
                if edits[row]?.isEmpty == true { edits[row] = nil }
            } else {
                edits[row, default: [:]][column] = .some(value)
            }
        }
        dataVersion += 1
    }

    func addRow(copying source: Int? = nil) {
        guard canEdit, isSQL else { return }
        var row: [String?] = Array(repeating: nil, count: columns.count)
        if let source {
            row = (0..<columns.count).map { value(row: source, column: $0) }
            for (i, c) in columns.enumerated() where primaryKey.contains(c.name) { row[i] = nil }
        }
        // Columns with defaults start as "DEFAULT" (omitted on insert).
        inserted.append(row)
        insertedDefaults.append(Set(columns.indices.filter { idx in
            source == nil || primaryKey.contains(columns[idx].name)
        }))
        selection = IndexSet(integer: displayRowCount - 1)
        dataVersion += 1
    }

    /// For inserted rows: column indexes still using the server default (not sent in INSERT).
    var insertedDefaults: [Set<Int>] = []

    func markDefaultOverridden(row: Int, column: Int) {
        let i = row - baseRowCount
        guard i >= 0, i < insertedDefaults.count else { return }
        insertedDefaults[i].remove(column)
    }

    func isDefault(row: Int, column: Int) -> Bool {
        let i = row - baseRowCount
        guard i >= 0, i < insertedDefaults.count else { return false }
        return insertedDefaults[i].contains(column)
    }

    func deleteRows(_ rows: IndexSet) {
        guard canEdit else { return }
        var removeInserted: [Int] = []
        for r in rows {
            if r >= baseRowCount { removeInserted.append(r - baseRowCount) } else if deleted.contains(r) { deleted.remove(r) } else { deleted.insert(r) }
        }
        for i in removeInserted.sorted(by: >) {
            inserted.remove(at: i)
            insertedDefaults.remove(at: i)
        }
        dataVersion += 1
    }

    func discardChanges() {
        edits = [:]
        deleted = []
        inserted = []
        insertedDefaults = []
        commitError = nil
        dataVersion += 1
    }

    func keyFor(row: Int) -> [String: String?] {
        var key: [String: String?] = [:]
        for pk in primaryKey {
            if let idx = columns.firstIndex(where: { $0.name == pk }) {
                key[pk] = .some(result?.rows[row][idx])
            }
        }
        return key
    }

    func pendingChanges() -> [RowChange] {
        var changes: [RowChange] = []
        for row in edits.keys.sorted() where !deleted.contains(row) {
            var values: [String: String?] = [:]
            for (col, v) in edits[row]! { values[columns[col].name] = .some(v) }
            changes.append(.update(key: keyFor(row: row), values: values))
        }
        for (i, row) in inserted.enumerated() {
            var values: [String: String?] = [:]
            for (col, v) in row.enumerated() where !insertedDefaults[i].contains(col) { values[columns[col].name] = .some(v) }
            changes.append(.insert(values: values))
        }
        for row in deleted.sorted() { changes.append(.delete(key: keyFor(row: row))) }
        return changes
    }

    func pendingSQL() -> [String] {
        guard let sql = session?.sqlDriver else { return [] }
        return SQLChangeBuilder.statements(for: pendingChanges(), table: ref, columnOrder: columns.map(\.name), dialect: sql.dialect)
    }

    func commit() {
        guard let session, hasChanges else { return }
        commitError = nil
        isLoading = true
        Task {
            do {
                if let mongo = session.mongoDriver {
                    let docs = result?.documents ?? []
                    for row in edits.keys.sorted() where !deleted.contains(row) {
                        for (col, v) in edits[row]! {
                            try await mongo.updateField(ref, document: docs[row], field: columns[col].name, newText: v)
                        }
                    }
                    if !deleted.isEmpty {
                        _ = try await mongo.deleteDocuments(ref, documents: deleted.sorted().map { docs[$0] })
                    }
                } else if let es = session.esDriver {
                    let docs = result?.documents ?? []
                    if !deleted.isEmpty {
                        _ = try await es.deleteDocuments(ref, documents: deleted.sorted().map { docs[$0] })
                    }
                } else if let redis = session.redisDriver {
                    let baseRows = result?.rows ?? []
                    for row in edits.keys.sorted() where !deleted.contains(row) {
                        for (col, v) in edits[row]! {
                            try await redis.updateCell(ref, row: baseRows[row], columnName: columns[col].name, newValue: v)
                        }
                    }
                    if !deleted.isEmpty {
                        try await redis.deleteEntries(ref, rows: deleted.sorted().map { baseRows[$0] })
                    }
                } else if let sql = session.sqlDriver {
                    _ = try await sql.runInTransaction(pendingSQL(), database: ref.database)
                }
                self.discardChanges()
                self.load()
                self.loadCount()
            } catch {
                self.commitError = error.localizedDescription
                self.isLoading = false
            }
        }
    }

    // MARK: Mongo documents

    func document(at row: Int) -> String? {
        guard let docs = result?.documents, row < docs.count else { return nil }
        return docs[row]
    }

    func saveDocument(original: String?, text: String) async throws {
        if let mongo = session?.mongoDriver {
            if let original {
                try await mongo.replaceDocument(ref, original: original, newText: text)
            } else {
                _ = try await mongo.insertDocument(ref, text: text)
            }
        } else if let es = session?.esDriver {
            if let original {
                try await es.replaceDocument(ref, original: original, newText: text)
            } else {
                _ = try await es.insertDocument(ref, text: text)
            }
        } else {
            return
        }
        load()
        loadCount()
    }

    // MARK: Export

    func exportAll(format: ExportFormat, to url: URL, progress: @escaping (Int) -> Void) async throws {
        guard let session else { return }
        let batch = 5000
        var offset = 0
        var allRows: [[String?]] = []
        var allDocs: [String] = []
        var cols: [ResultColumn] = []
        while true {
            let order = sort.isEmpty && isSQL ? primaryKey.map { SortKey(column: $0, ascending: true) } : sort
            let r = try await session.driver.fetch(ref, page: PageRequest(offset: offset, limit: batch, filter: appliedFilter, sort: order, projection: projectionText))
            if cols.isEmpty { cols = r.columns }
            if isMongo {
                allDocs += r.documents ?? []
            } else if isElasticsearch && format == .json {
                allDocs += r.documents ?? []
            } else {
                allRows += r.rows
            }
            offset += r.rows.count
            progress(offset)
            if r.rows.count < batch { break }
        }
        if isMongo && format != .json {
            let rebuilt = MongoDriverResultRebuilder.rows(fromDocuments: allDocs)
            cols = rebuilt.columns
            allRows = rebuilt.rows
        }
        let text: String
        if isElasticsearch && format == .json {
            text = "[\n" + allDocs.joined(separator: ",\n") + "\n]\n"
        } else {
            let dialect = session.sqlDriver?.dialect ?? .postgres
            text = Exporter.export(format, columns: cols, rows: allRows, documents: isMongo ? allDocs : nil,
                                   tableName: dialect.qualifiedName(ref), dialect: dialect)
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}

enum MongoDriverResultRebuilder {
    static func rows(fromDocuments docs: [String]) -> (columns: [ResultColumn], rows: [[String?]]) {
        let parsed = docs.compactMap { try? ShellParser.parseDocument($0) }
        let r = MongoDriver.documentsResult(parsed, statement: "", duration: 0)
        return (r.columns, r.rows)
    }
}

// MARK: - Query tab

@MainActor
@Observable
final class QueryTabModel {
    weak var session: ConnectionSession?
    /// Set when the tab is saved to or opened from a file; otherwise the title follows the UI language.
    var customTitle: String?
    var number: Int?
    var title: String {
        get { customTitle ?? (number.map { L("Query {0}", $0) } ?? L("Query")) }
        set { customTitle = newValue }
    }
    var text = "" {
        didSet { if text != savedText { isDirty = true } }
    }
    var database: String?
    var schema: String?
    var schemas: [String] = []
    var results: [QueryResult] = []
    var selectedResultID: UUID?
    var error: String?
    var errorStatement: String?
    var isRunning = false
    var runStarted: Date?
    var lastDuration: TimeInterval?
    var fileURL: URL?
    var isDirty = false
    var selectedRange = NSRange(location: 0, length: 0)
    var focusToken = 0
    var showJSON = false
    var splitFraction = 0.42
    private var savedText = ""
    private var task: Task<Void, Never>?

    init(session: ConnectionSession, database: String?, schema: String?) {
        self.session = session
        self.database = database
        self.schema = schema
        loadSchemas()
    }

    var selectedResult: QueryResult? {
        results.first { $0.id == selectedResultID } ?? results.last
    }

    func loadSchemas() {
        guard let session, session.kind == .postgres, let db = database else { schemas = []; return }
        let driver = session.driver
        Task { self.schemas = (try? await driver.schemas(in: db)) ?? [] }
    }

    func run(_ script: String) {
        guard let session, !isRunning else { return }
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isRunning = true
        error = nil
        errorStatement = nil
        runStarted = Date()
        let driver = session.driver
        let db = database, schema = schema
        let maxRows = Prefs.maxResultRows
        let started = Date()
        task = Task {
            var succeeded = true
            var summary = ""
            do {
                let r = try await driver.execute(trimmed, database: db, schema: schema, maxRows: maxRows)
                self.results = r
                self.selectedResultID = r.last(where: { $0.hasResultSet })?.id ?? r.last?.id
                summary = r.last?.summary ?? ""
                if let use = self.switchedDatabase(in: r) { self.database = use }
            } catch let e as ScriptError {
                self.results = e.results
                self.selectedResultID = e.results.last?.id
                self.error = e.message
                self.errorStatement = e.statement
                succeeded = false
                summary = e.message
            } catch {
                self.results = []
                self.error = error.localizedDescription
                succeeded = false
                summary = error.localizedDescription
            }
            let elapsed = Date().timeIntervalSince(started)
            self.lastDuration = elapsed
            self.isRunning = false
            self.runStarted = nil
            session.app?.history.add(HistoryEntry(
                connectionID: session.id, connectionName: session.config.displayName, database: db ?? "",
                text: trimmed, date: started, duration: elapsed, succeeded: succeeded, summary: String(summary.prefix(200))
            ))
            if self.touchesSchema(trimmed) {
                for node in session.databases where node.isExpanded { session.refresh(node) }
                for node in session.databases.flatMap({ $0.children ?? [] }) where node.isExpanded && !node.isLeaf { session.refresh(node) }
            }
        }
    }

    private func switchedDatabase(in results: [QueryResult]) -> String? {
        for r in results.reversed() {
            let kw = SQLSplitter.leadingKeyword(r.statement)
            if kw == "USE" {
                let name = r.statement.dropFirst(3).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "`;\"")))
                return name.isEmpty ? nil : name
            }
            if session?.kind == .redis, kw == "SELECT" {
                let parts = r.statement.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let idx = Int(parts[1]) { return "db\(idx)" }
            }
        }
        return nil
    }

    private func touchesSchema(_ sql: String) -> Bool {
        let upper = sql.uppercased()
        return ["CREATE ", "DROP ", "ALTER ", "RENAME ", ".DROP(", "CREATECOLLECTION", "RENAMECOLLECTION", ".INSERT",
                "SET ", "DEL ", "FLUSHDB", "HSET ", "LPUSH ", "RPUSH ", "SADD ", "ZADD ", "PUT ", "DELETE "].contains { upper.contains($0) }
    }

    func cancel() {
        guard let session, isRunning else { return }
        let driver = session.driver
        Task { await driver.cancelRunningQuery() }
        if !session.kind.isSQL {
            task?.cancel()
            isRunning = false
            error = L("Cancelled (the server may still finish the operation)")
        }
    }

    func markSaved(url: URL) {
        fileURL = url
        savedText = text
        isDirty = false
        title = url.deletingPathExtension().lastPathComponent
    }
}

// MARK: - Processes

@MainActor
@Observable
final class ProcessListModel {
    weak var session: ConnectionSession?
    var result: QueryResult?
    var error: String?
    var isLoading = false
    var autoRefresh = false {
        didSet { scheduleRefresh() }
    }
    var selection: IndexSet = []
    private var timer: Timer?

    init(session: ConnectionSession) {
        self.session = session
    }

    func load() {
        guard let session else { return }
        isLoading = true
        let driver = session.driver
        Task {
            do {
                self.result = try await driver.processList()
                self.error = nil
            } catch {
                self.error = error.localizedDescription
            }
            self.isLoading = false
        }
    }

    private func scheduleRefresh() {
        timer?.invalidate()
        guard autoRefresh else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.load() }
        }
    }

    var idColumn: Int? {
        result?.columns.firstIndex { ["pid", "id", "opid", "query_id", "task_id"].contains($0.name.lowercased()) }
    }

    func kill(rows: IndexSet) {
        guard let session, let result, let idCol = idColumn else { return }
        let ids = rows.compactMap { result.rows[$0][idCol] }
        session.app?.confirmIfNeeded(title: L("Terminate {0} session(s)?", ids.count), message: ids.joined(separator: ", "), actionTitle: L("Terminate")) { [weak self] in
            guard let self else { return }
            Task {
                for id in ids {
                    do {
                        if let sql = session.sqlDriver { try await sql.killProcess(id) }
                        else if let mongo = session.mongoDriver { try await mongo.killProcess(id) }
                        else if let redis = session.redisDriver { try await redis.killProcess(id) }
                        else if let es = session.esDriver { try await es.killProcess(id) }
                    } catch { session.app?.show(error: error) }
                }
                self.load()
            }
        }
    }
}

// MARK: - Query tab helpers

extension QueryTabModel {
    func runAll() {
        run(text)
    }

    func runCurrent() {
        guard let stmt = currentStatement() else { return }
        run(stmt)
    }

    func explain() {
        guard let stmt = currentStatement() else { return }
        let trimmed = stmt.trimmingCharacters(in: .whitespacesAndNewlines)
        if SQLSplitter.leadingKeyword(trimmed) == "EXPLAIN" {
            run(trimmed)
        } else if session?.kind == .sqlite {
            run("EXPLAIN QUERY PLAN " + trimmed)
        } else {
            run("EXPLAIN " + trimmed)
        }
    }

    /// The selection if any, otherwise the statement (SQL), line (Redis), or block (MongoDB / Elasticsearch) at the cursor.
    func currentStatement() -> String? {
        let ns = text as NSString
        let sel = NSRange(location: min(selectedRange.location, ns.length), length: min(selectedRange.length, max(0, ns.length - selectedRange.location)))
        if sel.length > 0 {
            return ns.substring(with: sel)
        }
        if let dialect = session?.sqlDriver?.dialect {
            return SQLSplitter.statement(at: sel.location, in: text, dialect: dialect) ?? text
        }
        if session?.kind == .redis {
            let lineRange = ns.lineRange(for: NSRange(location: min(sel.location, ns.length), length: 0))
            return ns.substring(with: lineRange).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return Self.block(at: sel.location, in: ns)
    }

    static func block(at location: Int, in ns: NSString) -> String {
        var lines: [NSRange] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byLines, .substringNotRequired]) { _, range, enclosing, _ in
            lines.append(NSRange(location: range.location, length: range.length))
            _ = enclosing
        }
        guard !lines.isEmpty else { return "" }
        func isBlank(_ r: NSRange) -> Bool { ns.substring(with: r).trimmingCharacters(in: .whitespaces).isEmpty }
        var idx = lines.lastIndex { $0.location <= location } ?? 0
        if isBlank(lines[idx]) {
            // Cursor on an empty line: use the block just above it.
            var j = idx
            while j > 0 && isBlank(lines[j]) { j -= 1 }
            if isBlank(lines[j]) { return "" }
            idx = j
        }
        var start = idx, end = idx
        while start > 0 && !isBlank(lines[start - 1]) { start -= 1 }
        while end < lines.count - 1 && !isBlank(lines[end + 1]) { end += 1 }
        let range = NSRange(location: lines[start].location, length: NSMaxRange(lines[end]) - lines[start].location)
        return ns.substring(with: range)
    }

    func switchDatabase(_ db: String) {
        database = db
        if session?.kind == .postgres { schema = "public" }
        loadSchemas()
    }

    func completionWords() -> [String] {
        guard let session else { return [] }
        var words = session.completionWords(database: database, schema: schema)
        words += session.databaseNames
        words += schemas
        return words
    }

    var cursorDescription: String {
        let ns = text as NSString
        let loc = min(selectedRange.location, ns.length)
        var line = 1
        var lineStart = 0
        ns.enumerateSubstrings(in: NSRange(location: 0, length: loc), options: [.byLines, .substringNotRequired]) { _, _, enclosing, _ in
            if NSMaxRange(enclosing) <= loc, NSMaxRange(enclosing) > 0, ns.character(at: NSMaxRange(enclosing) - 1) == 10 || ns.character(at: NSMaxRange(enclosing) - 1) == 13 {
                line += 1
                lineStart = NSMaxRange(enclosing)
            }
        }
        let col = loc - lineStart + 1
        return selectedRange.length > 0 ? L("Ln {0}, Col {1} ({2} selected)", line, col, selectedRange.length) : L("Ln {0}, Col {1}", line, col)
    }
}
