import SwiftUI
import WeDBCore

struct QueryTabView: View {
    @Environment(AppModel.self) private var app
    @Bindable var model: QueryTabModel

    var body: some View {
        VerticalSplit(fraction: $model.splitFraction) {
            VStack(spacing: 0) {
                toolbar
                Divider()
                CodeEditor(
                    text: $model.text,
                    language: language,
                    completions: { model.completionWords() },
                    onRun: { scope in scope == .all ? model.runAll() : model.runCurrent() },
                    onSelectionChange: { model.selectedRange = $0 },
                    focusToken: model.focusToken
                )
            }
        } bottom: {
            QueryResultsView(model: model)
        }
        .onAppear { model.focusToken += 1 }
    }

    private var language: CodeLanguage {
        if let d = model.session?.sqlDriver?.dialect { return .sql(d) }
        switch model.session?.kind {
        case .redis: return .redis
        case .elasticsearch: return .http
        default: return .mongo
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if model.isRunning {
                Button { model.cancel() } label: { Label(L("Stop"), systemImage: "stop.fill") }
                    .help(L("Cancel running query (⌘.)"))
            } else {
                Button { model.runCurrent() } label: { Label(model.selectedRange.length > 0 ? L("Run Selection") : L("Run"), systemImage: "play.fill") }
                    .help(L("Run the statement at the cursor or the selection (⌘↵)"))
                Button { model.runAll() } label: { Label(L("Run All"), systemImage: "forward.fill") }
                    .help(L("Run the whole script (⇧⌘↵)"))
                if model.session?.kind.isSQL == true {
                    Button { model.explain() } label: { Label(L("Explain"), systemImage: "list.bullet.indent") }
                        .help(L("EXPLAIN the current statement"))
                }
            }
            Divider().frame(height: 16)
            Menu {
                ForEach(model.session?.databaseNames ?? [], id: \.self) { db in
                    Button(db) { model.switchDatabase(db) }
                }
            } label: {
                Label(model.database ?? L("No database"), systemImage: "cylinder")
            }
            .fixedSize()
            .help(L("Database for this query tab"))
            if model.session?.kind == .postgres {
                Menu {
                    ForEach(model.schemas, id: \.self) { s in
                        Button(s) { model.schema = s }
                    }
                } label: {
                    Label(model.schema ?? "public", systemImage: "folder")
                }
                .fixedSize()
                .help(L("search_path schema"))
            }
            Spacer()
            if model.isRunning, let started = model.runStarted {
                TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
                    Text(String(format: "%.1fs", ctx.date.timeIntervalSince(started)))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                ProgressView().controlSize(.small)
            }
            Text(model.cursorDescription).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
            Menu {
                Button(L("Open File…")) { app.openFile() }
                Button(L("Save")) { app.saveSelectedTab(saveAs: false) }
                Button(L("Save As…")) { app.saveSelectedTab(saveAs: true) }
                Divider()
                Button(L("Copy Script")) { Panels.copy(model.text) }
                Button(L("Clear Editor")) { model.text = "" }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .buttonStyle(.borderless)
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 10)
        .frame(height: 34)
    }
}

/// Two panes stacked vertically with a draggable divider.
struct VerticalSplit<Top: View, Bottom: View>: View {
    @Binding var fraction: Double
    @ViewBuilder var top: Top
    @ViewBuilder var bottom: Bottom
    @State private var dragStart: Double?

    var body: some View {
        GeometryReader { geo in
            let total = max(geo.size.height, 1)
            let minPane = min(110, total / 3)
            let topHeight = min(max(total * fraction, minPane), total - minPane)
            VStack(spacing: 0) {
                top.frame(height: topHeight)
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(height: 1)
                    .overlay(Color.clear.frame(height: 9).contentShape(Rectangle()).onHover { inside in
                        if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }.gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("split")).onChanged { g in
                        let start = dragStart ?? topHeight
                        if dragStart == nil { dragStart = topHeight }
                        fraction = min(max((start + g.translation.height) / total, 0.1), 0.9)
                    }.onEnded { _ in dragStart = nil }))
                    .zIndex(1)
                bottom.frame(maxHeight: .infinity)
            }
            .coordinateSpace(name: "split")
        }
    }
}

struct QueryResultsView: View {
    @Environment(AppModel.self) private var app
    @Bindable var model: QueryTabModel
    @State private var showMessages = false
    @State private var valueRequest: ValueViewerRequest?
    @State private var gridSelection: IndexSet = []

    var body: some View {
        VStack(spacing: 0) {
            if let err = model.error {
                ErrorBanner(message: err + (model.errorStatement.map { "\n\n" + L("Statement:") + "\n" + $0 } ?? ""))
            }
            if model.results.count > 1 || (!model.results.isEmpty && model.results.contains { !$0.hasResultSet }) {
                resultTabs
                Divider()
            }
            content
            Divider()
            footer
        }
        .sheet(item: $valueRequest) { ValueViewerView(request: $0) }
    }

    private var resultTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(model.results.enumerated()), id: \.element.id) { idx, r in
                    let selected = !showMessages && model.selectedResult?.id == r.id
                    Button {
                        showMessages = false
                        model.selectedResultID = r.id
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: r.hasResultSet ? "tablecells" : "checkmark.circle").font(.caption)
                            Text(verbatim: "\(idx + 1): \(r.hasResultSet ? L("{0} rows", r.rows.count) : (r.affectedRows.map { L("{0} affected", $0) } ?? L("OK")))")
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(selected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .help(r.statement)
                }
                Button {
                    showMessages = true
                } label: {
                    Label(L("Messages"), systemImage: "text.alignleft")
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(showMessages ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var content: some View {
        if showMessages {
            messages
        } else if let r = model.selectedResult {
            if r.hasResultSet {
                if model.showJSON, let docs = r.documents {
                    JSONResultView(text: docs.joined(separator: ",\n"))
                } else {
                    DataGridView(
                        columns: r.columns,
                        rowCount: r.rows.count,
                        reloadToken: r.id.hashValue,
                        selection: $gridSelection,
                        value: { row, col in col < r.rows[row].count ? r.rows[row][col] : nil },
                        onOpenValue: { row, col in openValue(r, row: row, column: col) },
                        menuItems: { rows, col in menuItems(r, rows: rows, column: col) }
                    )
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle").font(.system(size: 28)).foregroundStyle(.green)
                    Text(r.summary).font(.callout)
                    Text(r.statement).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3).padding(.horizontal)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if model.isRunning {
            ProgressView(L("Running…")).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.error == nil {
            VStack(spacing: 6) {
                Text(L("Run a query to see results")).foregroundStyle(.secondary)
                Text(emptyHint)
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.clear
        }
    }

    private var messages: some View {
        List(model.results) { r in
            VStack(alignment: .leading, spacing: 3) {
                Text(r.statement).font(.callout.monospaced()).lineLimit(4).textSelection(.enabled)
                Text(r.summary).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let r = model.selectedResult, !showMessages {
                Text(r.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if r.isTruncated {
                    Label(L("Truncated at {0} rows (Settings › Max rows)", r.rows.count), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            } else if let d = model.lastDuration {
                Text(L("Finished in {0} ms", String(format: "%.0f", d * 1000))).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let r = model.selectedResult, r.hasResultSet, !showMessages {
                if r.documents != nil {
                    Picker("", selection: $model.showJSON) {
                        Text(L("Grid")).tag(false)
                        Text(verbatim: "JSON").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                ExportMenu(title: L("Export"), isSQL: model.session?.kind.isSQL == true, isMongo: model.session?.kind == .mongodb) { format in export(r, format: format) }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
    }

    private func openValue(_ r: QueryResult, row: Int, column: Int) {
        if let docs = r.documents, row < docs.count {
            valueRequest = ValueViewerRequest(title: L("Document {0}", row + 1), value: docs[row], typeName: "", editable: false)
            return
        }
        let col = r.columns[column]
        valueRequest = ValueViewerRequest(title: col.name, value: r.rows[row][column], typeName: col.typeName, editable: false)
    }

    private func menuItems(_ r: QueryResult, rows: IndexSet, column: Int?) -> [GridMenuItem] {
        var items: [GridMenuItem] = []
        if let column, let first = rows.first {
            let v = r.rows[first][column]
            items.append(GridMenuItem(title: L("Copy Value")) { Panels.copy(v ?? "NULL") })
            items.append(GridMenuItem(title: L("View Value…")) { openValue(r, row: first, column: column) })
            items.append(.separator)
        }
        let data = rows.map { r.rows[$0] }
        items.append(GridMenuItem(title: L("Copy Rows (TSV)")) { Panels.copy(Exporter.delimited(columns: r.columns, rows: data, separator: "\t", includeHeader: false)) })
        items.append(GridMenuItem(title: L("Copy Rows with Header")) { Panels.copy(Exporter.delimited(columns: r.columns, rows: data, separator: "\t")) })
        if model.session?.kind == .mongodb, let docs = r.documents {
            items.append(GridMenuItem(title: L("Copy as JSON")) { Panels.copy(Exporter.mongoJSON(rows.compactMap { $0 < docs.count ? docs[$0] : nil })) })
        } else if model.session?.kind == .elasticsearch, let docs = r.documents {
            items.append(GridMenuItem(title: L("Copy as JSON")) { Panels.copy("[\n" + rows.compactMap { $0 < docs.count ? docs[$0] : nil }.joined(separator: ",\n") + "\n]\n") })
        } else {
            items.append(GridMenuItem(title: L("Copy as JSON")) { Panels.copy(Exporter.json(columns: r.columns, rows: data)) })
            items.append(GridMenuItem(title: L("Copy as Markdown")) { Panels.copy(Exporter.markdown(columns: r.columns, rows: data)) })
            if model.session?.kind.isSQL == true {
                let dialect = model.session?.sqlDriver?.dialect ?? .postgres
                items.append(GridMenuItem(title: L("Copy as INSERT")) { Panels.copy(Exporter.sqlInserts(columns: r.columns, rows: data, tableName: "table_name", dialect: dialect)) })
            }
        }
        return items
    }

    private var emptyHint: String {
        switch model.session?.kind {
        case .mongodb:
            return L("e.g. {0}", "db.users.find({ age: { $gt: 18 } }).sort({ name: 1 })   ·   show collections")
        case .redis:
            return L("e.g. {0}", "GET mykey   ·   HGETALL user:1   ·   INFO server")
        case .elasticsearch:
            return L("e.g. {0}", "GET /_cat/indices?format=json   ·   GET /index/_search")
        default:
            return L("⌘↵ runs the statement at the cursor · ⇧⌘↵ runs everything")
        }
    }

    private func export(_ r: QueryResult, format: ExportFormat) {
        let dialect = model.session?.sqlDriver?.dialect ?? .postgres
        let isMongo = model.session?.kind == .mongodb
        let isES = model.session?.kind == .elasticsearch
        Panels.save(name: model.title, ext: format.fileExtension) { url in
            let text: String
            if isES && format == .json, let docs = r.documents {
                text = "[\n" + docs.joined(separator: ",\n") + "\n]\n"
            } else {
                var columns = r.columns, rows = r.rows
                if isMongo && r.documents != nil && format != .json {
                    let rebuilt = MongoDriverResultRebuilder.rows(fromDocuments: r.documents ?? [])
                    columns = rebuilt.columns
                    rows = rebuilt.rows
                }
                text = Exporter.export(format, columns: columns, rows: rows, documents: isMongo ? r.documents : nil, tableName: "table_name", dialect: dialect)
            }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                app.show(error: error, title: L("Export failed"))
            }
        }
    }
}

struct JSONResultView: View {
    let text: String
    @State private var shown = ""

    var body: some View {
        CodeEditor(text: $shown, language: .mongo, isEditable: false)
            .onAppear { shown = text }
            .onChange(of: text) { _, v in shown = v }
    }
}

// MARK: - Processes

struct ProcessListView: View {
    @Bindable var model: ProcessListModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { model.load() } label: { Label(L("Refresh"), systemImage: "arrow.clockwise") }
                Toggle(L("Auto-refresh (3s)"), isOn: $model.autoRefresh)
                    .toggleStyle(.checkbox)
                Spacer()
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(L("{0} sessions", model.result?.rows.count ?? 0)).font(.caption).foregroundStyle(.secondary)
                Button(role: .destructive) { model.kill(rows: model.selection) } label: {
                    Label(L("Terminate"), systemImage: "xmark.octagon")
                }
                .disabled(model.selection.isEmpty || model.idColumn == nil || model.session?.config.readOnly == true)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10)
            .frame(height: 34)
            Divider()
            if let err = model.error { ErrorBanner(message: err) }
            if let r = model.result {
                DataGridView(
                    columns: r.columns,
                    rowCount: r.rows.count,
                    reloadToken: r.id.hashValue,
                    selection: $model.selection,
                    value: { row, col in col < r.rows[row].count ? r.rows[row][col] : nil },
                    menuItems: { rows, col in
                        var items: [GridMenuItem] = []
                        if let col, let first = rows.first {
                            items.append(GridMenuItem(title: L("Copy Value")) { Panels.copy(r.rows[first][col] ?? "NULL") })
                        }
                        items.append(GridMenuItem(title: L("Copy Rows")) {
                            Panels.copy(Exporter.delimited(columns: r.columns, rows: rows.map { r.rows[$0] }, separator: "\t"))
                        })
                        items.append(.separator)
                        items.append(GridMenuItem(title: L("Terminate…"), isEnabled: model.idColumn != nil && model.session?.config.readOnly != true) { model.kill(rows: rows) })
                        return items
                    }
                )
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onDisappear { model.autoRefresh = false }
    }
}

// MARK: - History

struct HistoryView: View {
    @Environment(AppModel.self) private var app
    @State private var search = ""
    @State private var onlyCurrent = true
    @State private var selection: Set<UUID> = []

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                TextField(L("Search history"), text: $search)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Toggle(L("This connection only"), isOn: $onlyCurrent)
                        .toggleStyle(.checkbox)
                        .disabled(app.selectedConnectionID == nil)
                    Spacer()
                    Button(L("Clear…")) {
                        app.confirm = ConfirmRequest(title: L("Clear query history?"), message: L("All {0} entries will be removed.", app.history.entries.count), actionTitle: L("Clear")) {
                            app.history.clear()
                        }
                    }
                    .buttonStyle(.borderless)
                }
                .font(.callout)
            }
            .padding(10)
            Divider()
            List(selection: $selection) {
                ForEach(entries) { e in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(e.text)
                            .font(.system(size: 11.5, design: .monospaced))
                            .lineLimit(4)
                        HStack(spacing: 4) {
                            Image(systemName: e.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(e.succeeded ? .green : .red)
                            Text(Self.relative(e.date))
                            Text("·")
                            Text(e.database.isEmpty ? e.connectionName : "\(e.connectionName) / \(e.database)").lineLimit(1)
                            Spacer()
                            Text(String(format: "%.0f ms", e.duration * 1000))
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help(e.summary)
                    }
                    .padding(.vertical, 2)
                    .tag(e.id)
                }
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                Button(L("Open in New Query Tab")) { open(ids) }
                Button(L("Insert into Current Editor")) { insert(ids) }
                Button(L("Copy")) { Panels.copy(texts(ids)) }
                Divider()
                Button(L("Delete")) { app.history.remove(ids) }
            } primaryAction: { ids in
                open(ids)
            }
        }
    }

    static func relative(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 60 { return L("just now") }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        f.locale = Locale(identifier: Localizer.shared.isChinese ? "zh-Hans" : "en")
        return f.localizedString(for: date, relativeTo: Date())
    }

    private var entries: [HistoryEntry] {
        app.history.entries.filter { e in
            (!onlyCurrent || app.selectedConnectionID == nil || e.connectionID == app.selectedConnectionID)
                && (search.isEmpty || e.text.localizedCaseInsensitiveContains(search))
        }
    }

    private func texts(_ ids: Set<UUID>) -> String {
        app.history.entries.filter { ids.contains($0.id) }.map(\.text).joined(separator: "\n\n")
    }

    private func targetSession(for ids: Set<UUID>) -> ConnectionSession? {
        if let e = app.history.entries.first(where: { ids.contains($0.id) }), let s = app.sessions[e.connectionID], s.isConnected {
            app.select(s.id)
            return s
        }
        if let s = app.selectedSession, s.isConnected { return s }
        return nil
    }

    private func open(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        guard let s = targetSession(for: ids) else {
            app.alert = AppAlert(title: L("Not connected"), message: L("Connect to a database first."))
            return
        }
        let db = app.history.entries.first { ids.contains($0.id) }?.database
        s.openQuery(database: db?.isEmpty == false ? db : nil, text: texts(ids))
    }

    private func insert(_ ids: Set<UUID>) {
        guard let tab = app.selectedSession?.selectedTab, case .query(let q) = tab.content else {
            open(ids)
            return
        }
        q.text += (q.text.isEmpty || q.text.hasSuffix("\n") ? "" : "\n") + texts(ids)
    }
}
