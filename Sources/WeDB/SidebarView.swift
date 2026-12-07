import SwiftUI
import WeDBCore

struct SidebarView: View {
    @Environment(AppModel.self) private var app
    @State private var selection: String?
    @State private var filter = ""
    @State private var collapsed: Set<UUID> = []

    var body: some View {
        List(selection: $selection) {
            if app.store.connections.isEmpty {
                Text(L("No connections yet.\nClick + below to add one."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
            ForEach(app.store.groups, id: \.self) { group in
                Section(group.isEmpty ? L("Connections") : group) {
                    ForEach(app.store.connections.filter { $0.group == group }) { config in
                        ConnectionTreeView(config: config, session: app.sessions[config.id], filter: filter, isExpanded: Binding(
                            get: { !collapsed.contains(config.id) },
                            set: { if $0 { collapsed.remove(config.id) } else { collapsed.insert(config.id) } }
                        ))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first { menu(for: id) }
        } primaryAction: { ids in
            if let id = ids.first { primaryAction(id) }
        }
        .onChange(of: selection) { _, newValue in
            if let newValue { select(newValue) }
        }
        .onChange(of: app.selectedConnectionID) { _, id in
            if let id, selection.map({ !$0.contains(id.uuidString) }) ?? true { selection = "c|\(id.uuidString)" }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 6) {
                    Menu {
                        ForEach(DatabaseKind.allCases) { kind in
                            Button(L("New {0} Connection…", kind.displayName)) { app.newConnection(kind: kind) }
                        }
                        Divider()
                        Button(L("Import Connections…")) { app.importConnections() }
                        Button(L("Export Connections…")) { app.exportConnections() }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(L("Add connection"))
                    TextField(L("Filter tables"), text: $filter)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                }
                .padding(8)
            }
            .background(.bar)
        }
    }

    // MARK: Selection

    private func parse(_ tag: String) -> (UUID, TreeNode?)? {
        let parts = tag.split(separator: "|", maxSplits: 2).map(String.init)
        guard parts.count >= 2, let id = UUID(uuidString: parts[1]) else { return nil }
        if parts[0] == "n", parts.count == 3, let s = app.sessions[id] {
            return (id, s.findNode(parts[2]))
        }
        return (id, nil)
    }

    private func select(_ tag: String) {
        guard let (id, node) = parse(tag) else { return }
        app.select(id)
        if let node, case .object(let ref, _) = node.kind {
            app.sessions[id]?.openTable(ref)
        }
    }

    private func primaryAction(_ tag: String) {
        guard let (id, node) = parse(tag) else { return }
        guard let node else {
            if let c = app.store.connections.first(where: { $0.id == id }) {
                if app.sessions[id]?.isConnected == true {
                    if collapsed.contains(id) { collapsed.remove(id) } else { collapsed.insert(id) }
                } else {
                    app.open(c)
                }
            }
            return
        }
        guard let s = app.sessions[id] else { return }
        switch node.kind {
        case .object(let ref, _): s.openTable(ref)
        default:
            node.isExpanded.toggle()
            if node.isExpanded { Task { await s.loadChildren(node) } }
        }
    }

    @ViewBuilder
    private func menu(for tag: String) -> some View {
        if let (id, node) = parse(tag) {
            if let node, let s = app.sessions[id] {
                nodeMenu(node, session: s)
            } else if let c = app.store.connections.first(where: { $0.id == id }) {
                connectionMenu(c)
            }
        }
    }

    @ViewBuilder
    private func connectionMenu(_ c: ConnectionConfig) -> some View {
        let s = app.sessions[c.id]
        if s?.isConnected == true, let s {
            Button(L("New Query")) { app.select(c.id); s.openQuery() }
            Button(L("Server Activity")) { app.select(c.id); s.openProcesses() }
            Button(L("Refresh")) { Task { await s.reloadDatabases() } }
            Divider()
            Button(L("Backup Database…")) { app.select(c.id); s.openBackup() }
            Button(L("Restore from Backup…")) { app.select(c.id); s.openRestore() }
                .disabled(c.readOnly)
            if c.kind == .elasticsearch {
                Button(L("New Index…")) { s.createIndex() }
                    .disabled(c.readOnly)
            } else if c.kind != .sqlite && c.kind != .redis {
                Button(L("New Database…")) { s.createDatabase() }
                    .disabled(c.readOnly)
            }
            Divider()
            Button(L("Reconnect")) { Task { await s.reconnect() } }
            Button(L("Disconnect")) { app.disconnect(c.id) }
        } else {
            Button(L("Connect")) { app.open(c) }
        }
        Divider()
        Button(L("Edit…")) { app.edit(c) }
        Button(L("Duplicate")) { app.duplicate(c) }
        Button(L("Copy Connection URL")) { app.copyURL(c) }
        Divider()
        Button(L("Delete…"), role: .destructive) { app.delete(c) }
    }

    @ViewBuilder
    private func nodeMenu(_ node: TreeNode, session s: ConnectionSession) -> some View {
        let readOnly = s.config.readOnly
        switch node.kind {
        case .database(let db):
            Button(L("New Query")) { s.openQuery(database: db) }
            Button(L("Refresh")) { s.refresh(node) }
            switch s.kind {
            case .mongodb:
                Button(L("New Collection…")) { s.createCollection(in: db) }.disabled(readOnly)
            case .postgres:
                Button(L("New Schema…")) { s.createSchema(in: db) }.disabled(readOnly)
            case .redis:
                Button(L("New Key…")) { s.createRedisKey(in: db) }.disabled(readOnly)
            case .elasticsearch:
                Button(L("New Index…")) { s.createIndex() }.disabled(readOnly)
            case .mysql, .mariadb, .sqlite, .clickhouse:
                Button(L("New Table…")) { s.createTable(in: db, schema: nil) }.disabled(readOnly)
            }
            Button(L("Copy Name")) { Panels.copy(db) }
            Divider()
            Button(L("Backup Database…")) { s.openBackup(database: db) }
            Button(L("Restore from Backup…")) { s.openRestore(database: db) }
                .disabled(readOnly)
            if s.kind == .redis {
                Divider()
                Button(L("Flush Database…"), role: .destructive) { s.dropDatabase(db) }.disabled(readOnly)
            } else if s.kind != .sqlite && s.kind != .elasticsearch {
                Divider()
                Button(L("Drop Database…"), role: .destructive) { s.dropDatabase(db) }.disabled(readOnly)
            }
        case .schema(let db, let schema):
            Button(L("New Query")) { s.openQuery(database: db, schema: schema) }
            Button(L("Refresh")) { s.refresh(node) }
            Button(L("New Table…")) { s.createTable(in: db, schema: schema) }.disabled(readOnly)
            Button(L("Copy Name")) { Panels.copy(schema) }
            Divider()
            Button(L("Backup Schema…")) { s.openBackup(database: db, schema: schema) }
            Button(L("Restore from Backup…")) { s.openRestore(database: db, schema: schema) }
                .disabled(readOnly)
            if schema != "pg_catalog" && schema != "information_schema" {
                Divider()
                Button(L("Drop Schema…"), role: .destructive) { s.dropSchema(schema, in: db) }.disabled(readOnly)
            }
        case .object(let ref, let obj):
            Button(L("Open Data")) { s.openTable(ref, mode: .data) }
            Button(L("Open Structure")) { s.openTable(ref, mode: .structure) }
            if s.kind != .mongodb {
                Button(L("Show DDL")) { s.openTable(ref, mode: .ddl) }
            }
            Button(s.kind.isSQL ? L("New Query with SELECT") : L("New Query Template")) {
                s.openQuery(database: ref.database, schema: ref.schema, text: s.selectTemplate(ref))
            }
            Button(L("Copy Name")) { Panels.copy(ref.name) }
            if ref.kind != .systemCollection {
                let backupLabel: String = {
                    switch s.kind {
                    case .mongodb: return L("Backup Collection…")
                    case .elasticsearch: return L("Backup Index…")
                    case .redis: return L("Backup Key…")
                    default: return L("Backup Table…")
                    }
                }()
                Button(backupLabel) { s.openBackup(database: ref.database, schema: ref.schema, object: obj) }
            }
            if ref.kind != .systemCollection && s.kind != .elasticsearch {
                Divider()
                Button(L("Rename…")) { s.renameObject(ref) }.disabled(readOnly)
            }
            if !ref.kind.isView {
                if ref.kind == .systemCollection || s.kind == .elasticsearch { Divider() }
                let emptyLabel: String = {
                    switch s.kind {
                    case .mongodb, .elasticsearch: return L("Delete All Documents…")
                    case .redis: return L("Clear Key…")
                    default: return L("Truncate…")
                    }
                }()
                Button(emptyLabel, role: .destructive) { s.truncate(ref) }
                    .disabled(readOnly)
            }
            Button(L("Drop…"), role: .destructive) { s.dropObject(ref) }
                .disabled(readOnly)
        }
    }
}

struct ConnectionTreeView: View {
    let config: ConnectionConfig
    let session: ConnectionSession?
    let filter: String
    @Binding var isExpanded: Bool

    var body: some View {
        if let session, session.isConnected {
            DisclosureGroup(isExpanded: $isExpanded) {
                if let err = session.databasesError {
                    Text(err).font(.caption).foregroundStyle(.red).lineLimit(3)
                }
                ForEach(session.databases) { node in
                    TreeNodeView(node: node, session: session, filter: filter)
                }
            } label: {
                ConnectionRowView(config: config, session: session)
            }
            .tag("c|\(config.id.uuidString)")
        } else {
            ConnectionRowView(config: config, session: session)
                .tag("c|\(config.id.uuidString)")
        }
    }
}

struct ConnectionRowView: View {
    let config: ConnectionConfig
    let session: ConnectionSession?

    var body: some View {
        HStack(spacing: 7) {
            DatabaseIcon(kind: config.kind, size: 18)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(config.displayName).lineLimit(1)
                    if config.readOnly {
                        Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary).help(L("Read-only"))
                    }
                }
                Text(config.kind.isFileBased ? config.database : (config.uri.isEmpty ? "\(config.host):\(String(config.port))" : "URI"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
            if let color = config.tagColor {
                Circle().fill(color).frame(width: 7, height: 7)
            }
            statusView
        }
        .padding(.vertical, 1)
    }

    @ViewBuilder
    private var statusView: some View {
        switch session?.status {
        case .connected:
            Circle().fill(.green).frame(width: 7, height: 7).help(L("Connected"))
        case .connecting:
            ProgressView().controlSize(.mini)
        case .failed(let m):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption).help(m)
        default:
            EmptyView()
        }
    }
}

struct TreeNodeView: View {
    let node: TreeNode
    let session: ConnectionSession
    let filter: String

    var body: some View {
        if node.isLeaf {
            leafLabel
                .tag(tag)
        } else {
            DisclosureGroup(isExpanded: Binding(
                get: { node.isExpanded || (!filter.isEmpty && node.children != nil) },
                set: { expanded in
                    node.isExpanded = expanded
                    if expanded { Task { await session.loadChildren(node) } }
                }
            )) {
                if node.isLoading && node.children == nil {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(L("Loading…")).font(.caption).foregroundStyle(.secondary)
                    }
                } else if let err = node.error {
                    Text(err).font(.caption).foregroundStyle(.red).lineLimit(4).help(err)
                } else if let children = node.children {
                    let visible = filtered(children)
                    if visible.isEmpty {
                        Text(filter.isEmpty ? L("Empty") : L("No match")).font(.caption).foregroundStyle(.tertiary)
                    }
                    ForEach(visible) { child in
                        TreeNodeView(node: child, session: session, filter: filter)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: icon).foregroundStyle(.secondary).frame(width: 16)
                    Text(node.title).lineLimit(1)
                    Spacer(minLength: 0)
                    if let n = node.children?.count, isObjectContainer {
                        Text("\(n)").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
            .tag(tag)
        }
    }

    private var tag: String { "n|\(session.id.uuidString)|\(node.id)" }

    private var isObjectContainer: Bool {
        if case .schema = node.kind { return true }
        if case .database = node.kind, session.kind != .postgres { return true }
        return false
    }

    private func filtered(_ children: [TreeNode]) -> [TreeNode] {
        guard !filter.isEmpty else { return children }
        return children.filter { !$0.isLeaf || $0.title.localizedCaseInsensitiveContains(filter) }
    }

    private var icon: String {
        switch node.kind {
        case .database: return "cylinder"
        case .schema: return "folder"
        case .object: return "tablecells"
        }
    }

    private var leafLabel: some View {
        guard case .object(_, let obj) = node.kind else { return AnyView(Text(node.title)) }
        let (symbol, color): (String, Color) = {
            switch obj.kind {
            case .table: return ("tablecells", .blue)
            case .view: return ("eye", .purple)
            case .materializedView: return ("eye.fill", .purple)
            case .collection: return ("doc.on.doc", .green)
            case .systemCollection: return ("gearshape", .gray)
            case .index: return ("magnifyingglass.circle", .indigo)
            case .key: return ("key.horizontal", .orange)
            }
        }()
        return AnyView(
            HStack(spacing: 5) {
                Image(systemName: symbol).foregroundStyle(color).frame(width: 16)
                Text(obj.name).lineLimit(1)
                Spacer(minLength: 0)
                if obj.kind == .key, let typeTag = obj.comment, !typeTag.isEmpty {
                    Text(typeTag).font(.caption2).foregroundStyle(.tertiary)
                } else if let est = obj.rowEstimate, est > 0 {
                    Text(Self.compact(est)).font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .help(obj.comment.map { "\(obj.kind.displayName) · \($0)" } ?? obj.kind.displayName)
        )
    }

    static func compact(_ n: Int) -> String {
        switch n {
        case ..<1000: return "\(n)"
        case ..<1_000_000: return String(format: "%.1fK", Double(n) / 1000)
        default: return String(format: "%.1fM", Double(n) / 1_000_000)
        }
    }
}

extension ConnectionSession {
    func findNode(_ id: String) -> TreeNode? {
        func search(_ nodes: [TreeNode]) -> TreeNode? {
            for n in nodes {
                if n.id == id { return n }
                if let c = n.children, let found = search(c) { return found }
            }
            return nil
        }
        return search(databases)
    }
}
