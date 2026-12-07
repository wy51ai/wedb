import SwiftUI
import WeDBCore

struct WorkspaceView: View {
    @Environment(AppModel.self) private var app
    let session: ConnectionSession

    var body: some View {
        VStack(spacing: 0) {
            if let color = session.config.tagColor {
                color.frame(height: 3)
            }
            TabStripView(session: session)
            Divider()
            if let tab = session.selectedTab {
                Group {
                    switch tab.content {
                    case .table(let m): TableTabView(model: m)
                    case .query(let m): QueryTabView(model: m)
                    case .processes(let m): ProcessListView(model: m)
                    }
                }
                .id(tab.id)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "rectangle.on.rectangle.slash").font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
                    Text(L("No open tabs")).foregroundStyle(.secondary)
                    Text(L("Select a table in the sidebar, or")).font(.callout).foregroundStyle(.tertiary)
                    Button(L("Open a Query Tab")) { session.openQuery() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct TabStripView: View {
    let session: ConnectionSession
    @State private var hovered: UUID?

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 1) {
                        ForEach(session.tabs) { tab in
                            tabButton(tab)
                                .id(tab.id)
                        }
                    }
                    // Lines the first tab up with the window title above it.
                    .padding(.leading, 10)
                    .padding(.trailing, 4)
                }
                .onChange(of: session.selectedTabID) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id) } }
                }
            }
            Button { session.openQuery() } label: {
                Image(systemName: "plus").frame(width: 26, height: 26)
            }
            .buttonStyle(.borderless)
            .help(L("New query tab (⌘T)"))
            .padding(.trailing, 6)
        }
        .frame(height: 32)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func tabButton(_ tab: WorkspaceTab) -> some View {
        let selected = tab.id == session.selectedTabID
        return HStack(spacing: 6) {
            Image(systemName: tab.icon).font(.caption).foregroundStyle(selected ? Color.accentColor : .secondary)
            Text(tab.title).lineLimit(1).font(.callout)
            if tab.hasUnsavedChanges {
                Circle().fill(.orange).frame(width: 6, height: 6)
            }
            Button { session.closeTab(tab.id) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .opacity(selected || hovered == tab.id ? 1 : 0)
            .help(L("Close tab (⌘W)"))
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(height: 26)
        .frame(maxWidth: 220)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(selected ? Color(nsColor: .controlBackgroundColor) : (hovered == tab.id ? Color.primary.opacity(0.05) : .clear))
                .shadow(color: .black.opacity(selected ? 0.12 : 0), radius: 1, y: 0.5)
        )
        .contentShape(Rectangle())
        .onTapGesture { session.selectedTabID = tab.id }
        .onHover { hovered = $0 ? tab.id : (hovered == tab.id ? nil : hovered) }
        .help(tabHelp(tab))
        .contextMenu {
            Button(L("Close")) { session.closeTab(tab.id) }
            Button(L("Close Other Tabs")) {
                for t in session.tabs where t.id != tab.id { session.closeTab(t.id) }
            }
            Button(L("Close Tabs to the Right")) {
                if let idx = session.tabs.firstIndex(where: { $0.id == tab.id }) {
                    for t in session.tabs[(idx + 1)...] { session.closeTab(t.id) }
                }
            }
        }
    }

    private func tabHelp(_ tab: WorkspaceTab) -> String {
        switch tab.content {
        case .table(let m): return "\(m.ref.database) · \(m.ref.displayName)"
        case .query(let m): return m.fileURL?.path ?? "\(m.title) · \(m.database ?? "")"
        case .processes: return L("Server activity")
        }
    }
}

// MARK: - Table tab

struct TableTabView: View {
    @Environment(AppModel.self) private var app
    @Bindable var model: TableDataModel
    @State private var valueRequest: ValueViewerRequest?
    @State private var documentRequest: DocumentEditorRequest?
    @State private var showSQLPreview = false
    @State private var exportProgress: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $model.mode) {
                    ForEach(availableModes) { Text(L($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                if model.mode == .data { filterBar } else { Spacer() }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            switch model.mode {
            case .data: dataView
            case .structure: StructureView(model: model)
            case .ddl: DDLView(model: model)
            }
        }
        .sheet(item: $valueRequest) { ValueViewerView(request: $0) }
        .sheet(item: $documentRequest) { req in
            DocumentEditorView(request: req) { original, text in
                try await model.saveDocument(original: original, text: text)
            }
        }
        .sheet(isPresented: $showSQLPreview) { SQLPreviewView(statements: model.pendingSQL()) }
    }

    private var availableModes: [TableDataModel.Mode] {
        model.isMongo ? [.data, .structure] : TableDataModel.Mode.allCases
    }

    private var filterPlaceholder: String {
        switch model.session?.kind {
        case .mongodb: return L("Filter") + "  { status: \"active\", age: { $gt: 18 } }"
        case .redis: return L("Filter fields or values")
        case .elasticsearch: return L("Query string or JSON DSL  e.g. status:active")
        default: return "WHERE  id > 100 AND name LIKE 'a%'"
        }
    }

    private var filterBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(model.appliedFilter.isEmpty ? Color.secondary : Color.accentColor)
            TextField("", text: $model.filterText, prompt: Text(verbatim: filterPlaceholder))
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .onSubmit { model.applyFilter() }
            if model.isMongo {
                TextField("", text: $model.projectionText, prompt: Text(verbatim: L("Projection") + "  { name: 1 }"))
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .frame(maxWidth: 220)
                    .onSubmit { model.applyFilter() }
            }
            Button(L("Apply")) { model.applyFilter() }
            if !model.appliedFilter.isEmpty || !model.filterText.isEmpty || !model.projectionText.isEmpty {
                Button { model.clearFilter() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .help(L("Clear filter"))
            }
            Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }
                .help(L("Reload (⌘R)"))
        }
    }

    private var dataView: some View {
        VStack(spacing: 0) {
            if let err = model.error {
                ErrorBanner(message: err)
            }
            ZStack {
                DataGridView(
                    columns: model.columns,
                    rowCount: model.displayRowCount,
                    reloadToken: model.dataVersion,
                    rowNumberOffset: model.offset,
                    editable: model.canEdit && !model.isElasticsearch,
                    sortKeys: model.sort,
                    selection: $model.selection,
                    value: { model.value(row: $0, column: $1) },
                    cellState: { r, c in
                        if model.isDefault(row: r, column: c) { return .serverDefault }
                        return model.isEdited(row: r, column: c) ? .edited : .normal
                    },
                    rowState: { r in
                        if r >= model.baseRowCount { return .inserted }
                        return model.deleted.contains(r) ? .deleted : .normal
                    },
                    onEdit: { r, c, v in model.setValue(v, row: r, column: c) },
                    onSort: { model.toggleSort($0) },
                    onOpenValue: { r, c in openValue(row: r, column: c) },
                    onDeleteRows: model.canEdit ? { model.deleteRows($0) } : nil,
                    menuItems: { rows, col in menuItems(rows: rows, column: col) }
                )
                if model.isLoading && model.result == nil {
                    ProgressView()
                }
            }
            if let err = model.commitError {
                ErrorBanner(message: L("Commit failed: {0}", err))
            }
            Divider()
            footer
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if model.isDocumentStore {
                Button {
                    documentRequest = DocumentEditorRequest(
                        title: L("Insert into {0}", model.ref.name),
                        original: nil,
                        text: "{\n  \n}",
                        isJSON: model.isElasticsearch
                    )
                } label: {
                    Image(systemName: "plus")
                }
                .help(L("Insert document"))
                .disabled(!model.canEdit)
            } else if model.isSQL {
                Button { model.addRow() } label: { Image(systemName: "plus") }
                    .help(L("Add row"))
                    .disabled(!model.canEdit)
            }
            Button { model.deleteRows(model.selection) } label: { Image(systemName: "minus") }
                .help(L("Delete selected rows (⌫)"))
                .disabled(!model.canEdit || model.selection.isEmpty)

            if model.hasChanges {
                Divider().frame(height: 16)
                Text(model.changeCount == 1 ? L("1 pending change") : L("{0} pending changes", model.changeCount))
                    .font(.callout).foregroundStyle(.orange)
                if model.isSQL {
                    Button(L("Preview SQL")) { showSQLPreview = true }
                }
                Button(L("Discard")) { model.discardChanges() }
                Button(L("Commit")) { model.commit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
                    .help(L("Commit changes (⌘S)"))
            } else if let reason = model.readOnlyReason, model.result != nil, reason != L("Loading structure…") {
                Label(reason, systemImage: "lock").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let exportProgress {
                ProgressView().controlSize(.small)
                Text(exportProgress).font(.caption).foregroundStyle(.secondary)
            }
            if model.isLoading && model.result != nil { ProgressView().controlSize(.small) }
            if let d = model.result?.duration {
                Text(String(format: "%.0f ms", d * 1000)).font(.caption).foregroundStyle(.tertiary)
            }
            ExportMenu(title: L("Export"), isSQL: model.isSQL, isMongo: model.isMongo) { format in exportAll(format) }
            Divider().frame(height: 16)
            Group {
                Button { model.firstPage() } label: { Image(systemName: "chevron.left.to.line") }
                    .disabled(!model.canGoBack).help(L("First page"))
                Button { model.previousPage() } label: { Image(systemName: "chevron.left") }
                    .disabled(!model.canGoBack).help(L("Previous page"))
                Text(model.pageDescription).font(.callout.monospacedDigit()).frame(minWidth: 110)
                Button { model.nextPage() } label: { Image(systemName: "chevron.right") }
                    .disabled(!model.canGoForward).help(L("Next page"))
                Button { model.lastPage() } label: { Image(systemName: "chevron.right.to.line") }
                    .disabled(!model.canGoForward || model.totalCount == nil).help(L("Last page"))
            }
            .buttonStyle(.borderless)
            Menu(L("{0}/page", model.pageSize)) {
                ForEach([50, 100, 200, 500, 1000, 5000], id: \.self) { n in
                    Button(L("{0} rows", n)) { model.pageSize = n; model.offset = 0; model.load() }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .frame(height: 32)
    }

    private func openValue(row: Int, column: Int) {
        guard column < model.columns.count else { return }
        if model.isDocumentStore, row < model.baseRowCount, let doc = model.document(at: row) {
            let v = model.value(row: row, column: column)
            let isComplex = model.isElasticsearch || (v.map { $0.hasPrefix("{") || $0.hasPrefix("[") } ?? false)
            if isComplex {
                if model.canEdit {
                    documentRequest = DocumentEditorRequest(title: L("Edit document"), original: doc, text: doc, isJSON: model.isElasticsearch)
                } else {
                    valueRequest = ValueViewerRequest(title: L("Document"), value: doc, typeName: "", editable: false)
                }
                return
            }
        }
        let col = model.columns[column]
        let editable = model.canEdit && !model.isElasticsearch && !model.deleted.contains(row)
        valueRequest = ValueViewerRequest(title: col.name, value: model.value(row: row, column: column), typeName: col.typeName, editable: editable) { newValue in
            model.setValue(newValue, row: row, column: column)
            if row >= model.baseRowCount { model.markDefaultOverridden(row: row, column: column) }
        }
    }

    private func menuItems(rows: IndexSet, column: Int?) -> [GridMenuItem] {
        var items: [GridMenuItem] = []
        let cols = model.columns
        if let column, let first = rows.first {
            let v = model.value(row: first, column: column)
            items.append(GridMenuItem(title: L("Copy Value")) { Panels.copy(v ?? "NULL") })
            items.append(GridMenuItem(title: L("View / Edit Value…")) { openValue(row: first, column: column) })
            if model.canEdit {
                items.append(GridMenuItem(title: L("Set to NULL")) { for r in rows { model.setValue(nil, row: r, column: column) } })
            }
            if first < model.baseRowCount {
                let name = cols[column].name
                items.append(GridMenuItem(title: L("Filter by This Value")) {
                    model.filterText = filterExpression(column: name, value: v)
                    model.applyFilter()
                })
            }
            items.append(.separator)
        }
        let rowData = rows.map { r in (0..<cols.count).map { model.value(row: r, column: $0) } }
        items.append(GridMenuItem(title: L("Copy Rows (TSV)")) { Panels.copy(Exporter.delimited(columns: cols, rows: rowData, separator: "\t", includeHeader: false)) })
        items.append(GridMenuItem(title: L("Copy Rows with Header")) { Panels.copy(Exporter.delimited(columns: cols, rows: rowData, separator: "\t")) })
        if model.isMongo {
            let docs = rows.compactMap { model.document(at: $0) }
            items.append(GridMenuItem(title: L("Copy as JSON")) { Panels.copy(Exporter.mongoJSON(docs)) })
        } else if model.isElasticsearch {
            let docs = rows.compactMap { model.document(at: $0) }
            items.append(GridMenuItem(title: L("Copy as JSON")) { Panels.copy("[\n" + docs.joined(separator: ",\n") + "\n]\n") })
        } else {
            items.append(GridMenuItem(title: L("Copy as JSON")) { Panels.copy(Exporter.json(columns: cols, rows: rowData)) })
            if model.isSQL {
                let dialect = model.session?.sqlDriver?.dialect ?? .postgres
                items.append(GridMenuItem(title: L("Copy as INSERT")) {
                    Panels.copy(Exporter.sqlInserts(columns: cols, rows: rowData, tableName: dialect.qualifiedName(model.ref), dialect: dialect))
                })
            }
        }
        if model.canEdit {
            items.append(.separator)
            if model.isDocumentStore {
                if let first = rows.first, let doc = model.document(at: first) {
                    items.append(GridMenuItem(title: L("Edit Document…")) {
                        documentRequest = DocumentEditorRequest(title: L("Edit document"), original: doc, text: doc, isJSON: model.isElasticsearch)
                    })
                    items.append(GridMenuItem(title: L("Duplicate Document…")) {
                        let copy: String
                        if model.isElasticsearch {
                            copy = doc.replacingOccurrences(of: #"(?m)^\s*"_id"\s*:.*,?\n"#, with: "", options: .regularExpression)
                        } else {
                            copy = doc.replacingOccurrences(of: #"(?m)^\s*_id:.*\n"#, with: "", options: .regularExpression)
                        }
                        documentRequest = DocumentEditorRequest(title: L("Insert into {0}", model.ref.name), original: nil, text: copy, isJSON: model.isElasticsearch)
                    })
                }
            } else if model.isSQL {
                items.append(GridMenuItem(title: L("Add Row")) { model.addRow() })
                if let first = rows.first {
                    items.append(GridMenuItem(title: L("Duplicate Row")) { model.addRow(copying: first) })
                }
            }
            items.append(GridMenuItem(title: rows.allSatisfy { model.deleted.contains($0) } ? L("Undelete Rows") : L("Delete Rows")) { model.deleteRows(rows) })
        }
        return items
    }

    private func filterExpression(column: String, value: String?) -> String {
        if model.isMongo {
            guard let value else { return "{ \(BSONText.quote(column)): null }" }
            if Double(value) != nil || value == "true" || value == "false" || value.hasPrefix("ObjectId(") || value.hasPrefix("ISODate(") {
                return "{ \(BSONText.quote(column)): \(value) }"
            }
            return "{ \(BSONText.quote(column)): \(BSONText.quote(value)) }"
        }
        if model.isRedis {
            return value ?? ""
        }
        if model.isElasticsearch {
            guard let value else { return "NOT _exists_:\(column)" }
            let escaped = value.replacingOccurrences(of: "\"", with: "\\\"")
            return "\(column):\"\(escaped)\""
        }
        let dialect = model.session?.sqlDriver?.dialect ?? .postgres
        guard let value else { return "\(dialect.quoteIdentifier(column)) IS NULL" }
        return "\(dialect.quoteIdentifier(column)) = \(dialect.literal(value))"
    }

    private func exportAll(_ format: ExportFormat) {
        Panels.save(name: model.ref.name, ext: format.fileExtension) { url in
            exportProgress = L("Exporting…")
            Task {
                do {
                    try await model.exportAll(format: format, to: url) { n in
                        Task { @MainActor in exportProgress = L("Exported {0} rows…", n) }
                    }
                    exportProgress = nil
                } catch {
                    exportProgress = nil
                    app.show(error: error, title: L("Export failed"))
                }
            }
        }
    }
}

struct ExportMenu: View {
    var title: String
    var isSQL: Bool = true
    var isMongo: Bool
    var action: (ExportFormat) -> Void

    var body: some View {
        Menu {
            ForEach(ExportFormat.allCases.filter { isSQL || $0 != .sqlInsert }) { f in
                Button(f == .json && isMongo ? L("JSON (Extended JSON)") : f.displayName) { action(f) }
            }
        } label: {
            Label(title, systemImage: "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(L("Export all rows matching the current filter"))
    }
}

struct ErrorBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
            ScrollView {
                Text(message)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 90)
            .fixedSize(horizontal: false, vertical: true)
            Button { Panels.copy(message) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .help(L("Copy error"))
        }
        .padding(8)
        .background(Color.red.opacity(0.08))
    }
}

// MARK: - Structure

struct StructureView: View {
    @Bindable var model: TableDataModel
    @State private var section = 0
    @State private var selectedColumnID: ColumnInfo.ID?
    @State private var selectedIndexID: IndexInfo.ID?
    @State private var selectedFKID: ForeignKeyInfo.ID?
    @State private var columnEditor: ColumnEditorRequest?
    @State private var showIndexEditor = false
    @State private var showFKEditor = false

    private var dialect: SQLDialect { model.session?.sqlDriver?.dialect ?? .postgres }

    private var showsIndexesTab: Bool { !model.isRedis && !model.isElasticsearch }
    private var showsForeignKeysTab: Bool {
        guard let kind = model.session?.kind else { return false }
        return [.postgres, .mysql, .mariadb, .sqlite].contains(kind)
    }
    private var canEditForeignKeys: Bool {
        guard let kind = model.session?.kind else { return false }
        return model.canEditStructure && [.postgres, .mysql, .mariadb].contains(kind)
    }
    private var canAddSQLIndex: Bool {
        guard let kind = model.session?.kind else { return false }
        return model.canEditStructure && [.postgres, .mysql, .mariadb, .sqlite, .mongodb].contains(kind)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let err = model.structureError {
                ErrorBanner(message: err)
            }
            if let s = model.structure {
                HStack(spacing: 8) {
                    Picker("", selection: $section) {
                        Text(L("Columns ({0})", s.columns.count)).tag(0)
                        if showsIndexesTab { Text(L("Indexes ({0})", s.indexes.count)).tag(1) }
                        if showsForeignKeysTab { Text(L("Foreign Keys ({0})", s.foreignKeys.count)).tag(2) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    structureActions(s)
                    Button { model.loadStructure() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help(L("Refresh"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                Divider()
                switch section {
                case 0: columnsTable(s)
                case 1: indexesTable(s)
                default: fkTable(s)
                }
                if model.isMongo {
                    Text(L("Fields are inferred from a sample of documents."))
                        .font(.caption).foregroundStyle(.secondary).padding(6)
                }
            } else if model.structureError == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(item: $columnEditor) { req in
            ColumnEditorSheet(model: model, dialect: dialect, existing: req.existing)
        }
        .sheet(isPresented: $showIndexEditor) {
            if model.isMongo {
                MongoIndexEditorSheet(model: model)
            } else {
                IndexEditorSheet(model: model, dialect: dialect)
            }
        }
        .sheet(isPresented: $showFKEditor) {
            ForeignKeyEditorSheet(model: model, dialect: dialect)
        }
    }

    @ViewBuilder
    private func structureActions(_ s: TableStructure) -> some View {
        if model.canEditStructure {
            switch section {
            case 0:
                if !model.isMongo {
                    let selectedCol = s.columns.first { $0.id == selectedColumnID }
                    Button { columnEditor = ColumnEditorRequest(existing: nil) } label: {
                        Label(L("Add Column"), systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    Button {
                        if let col = selectedCol { columnEditor = ColumnEditorRequest(existing: col) }
                    } label: {
                        Label(L("Edit"), systemImage: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .disabled(selectedCol == nil)
                    Button(role: .destructive) {
                        if let col = selectedCol { model.dropColumn(col) }
                    } label: {
                        Label(L("Drop"), systemImage: "minus")
                    }
                    .buttonStyle(.borderless)
                    .disabled(selectedCol == nil)
                }
            case 1:
                let selectedIdx = s.indexes.first { $0.id == selectedIndexID }
                if canAddSQLIndex {
                    Button { showIndexEditor = true } label: {
                        Label(L("Add Index"), systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                }
                Button(role: .destructive) {
                    if let idx = selectedIdx { model.dropIndex(idx) }
                } label: {
                    Label(L("Drop"), systemImage: "minus")
                }
                .buttonStyle(.borderless)
                .disabled(selectedIdx == nil || (selectedIdx?.isPrimary == true && (model.isMongo || model.session?.kind == .sqlite || model.session?.kind == .clickhouse)))
            default:
                if canEditForeignKeys {
                    let selectedFK = s.foreignKeys.first { $0.id == selectedFKID }
                    Button { showFKEditor = true } label: {
                        Label(L("Add Foreign Key"), systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    Button(role: .destructive) {
                        if let fk = selectedFK { model.dropForeignKey(fk) }
                    } label: {
                        Label(L("Drop"), systemImage: "minus")
                    }
                    .buttonStyle(.borderless)
                    .disabled(selectedFK == nil)
                }
            }
        }
    }

    private func columnsTable(_ s: TableStructure) -> some View {
        Table(s.columns, selection: $selectedColumnID) {
            TableColumn("#") { c in Text(verbatim: "\((s.columns.firstIndex(of: c) ?? 0) + 1)").foregroundStyle(.secondary) }
                .width(30)
            TableColumn(L("Name")) { c in
                HStack(spacing: 4) {
                    if c.isPrimaryKey || s.primaryKey.contains(c.name) { Image(systemName: "key.fill").foregroundStyle(.yellow).font(.caption) }
                    Text(c.name).fontWeight(.medium)
                }
            }
            TableColumn(L("Type")) { c in Text(c.dataType).font(.body.monospaced()) }
            TableColumn(L("Nullable")) { c in Image(systemName: c.nullable ? "checkmark" : "minus").foregroundStyle(c.nullable ? .primary : .tertiary) }
                .width(60)
            TableColumn(L("Default")) { c in Text(c.defaultValue ?? "").font(.body.monospaced()).foregroundStyle(.secondary) }
            TableColumn(L("Extra")) { c in Text(c.extra).foregroundStyle(.secondary) }
            TableColumn(L("Comment")) { c in Text(c.comment).foregroundStyle(.secondary) }
        }
        .contextMenu(forSelectionType: ColumnInfo.ID.self) { ids in
            if let id = ids.first, let col = s.columns.first(where: { $0.id == id }) {
                if model.canEditStructure && !model.isMongo {
                    Button(L("Edit Column…")) { columnEditor = ColumnEditorRequest(existing: col) }
                }
                Button(L("Copy Name")) { Panels.copy(col.name) }
                if model.canEditStructure && !model.isMongo {
                    Divider()
                    Button(L("Drop Column…"), role: .destructive) { model.dropColumn(col) }
                }
            }
        } primaryAction: { ids in
            if model.canEditStructure && !model.isMongo, let id = ids.first, let col = s.columns.first(where: { $0.id == id }) {
                columnEditor = ColumnEditorRequest(existing: col)
            }
        }
    }

    private func indexesTable(_ s: TableStructure) -> some View {
        Table(s.indexes, selection: $selectedIndexID) {
            TableColumn(L("Name")) { i in Text(i.name).fontWeight(.medium) }
            TableColumn(L("Columns")) { i in Text(i.columns.joined(separator: ", ")).font(.body.monospaced()) }
            TableColumn(L("Unique")) { i in Image(systemName: i.isUnique ? "checkmark" : "minus").foregroundStyle(i.isUnique ? .primary : .tertiary) }
                .width(55)
            TableColumn(L("Primary")) { i in Image(systemName: i.isPrimary ? "key.fill" : "minus").foregroundStyle(i.isPrimary ? .yellow : .secondary) }
                .width(55)
            TableColumn(L("Definition")) { i in Text(i.definition).font(.caption.monospaced()).foregroundStyle(.secondary).help(i.definition) }
        }
        .contextMenu(forSelectionType: IndexInfo.ID.self) { ids in
            if let id = ids.first, let idx = s.indexes.first(where: { $0.id == id }) {
                Button(L("Copy Name")) { Panels.copy(idx.name) }
                if !idx.definition.isEmpty {
                    Button(L("Copy Definition")) { Panels.copy(idx.definition) }
                }
                if model.canEditStructure && !(idx.isPrimary && (model.isMongo || model.session?.kind == .sqlite || model.session?.kind == .clickhouse)) {
                    Divider()
                    Button(L("Drop Index…"), role: .destructive) { model.dropIndex(idx) }
                }
            }
        }
    }

    private func fkTable(_ s: TableStructure) -> some View {
        Table(s.foreignKeys, selection: $selectedFKID) {
            TableColumn(L("Name")) { f in Text(f.name).fontWeight(.medium) }
            TableColumn(L("Columns")) { f in Text(f.columns.joined(separator: ", ")).font(.body.monospaced()) }
            TableColumn(L("References")) { f in Text(verbatim: "\(f.referencedTable)(\(f.referencedColumns.joined(separator: ", ")))").font(.body.monospaced()) }
            TableColumn(L("On Update")) { f in Text(f.onUpdate).foregroundStyle(.secondary) }
            TableColumn(L("On Delete")) { f in Text(f.onDelete).foregroundStyle(.secondary) }
        }
        .contextMenu(forSelectionType: ForeignKeyInfo.ID.self) { ids in
            if let id = ids.first, let fk = s.foreignKeys.first(where: { $0.id == id }) {
                Button(L("Copy Name")) { Panels.copy(fk.name) }
                if canEditForeignKeys {
                    Divider()
                    Button(L("Drop Foreign Key…"), role: .destructive) { model.dropForeignKey(fk) }
                }
            }
        }
    }
}

struct DDLView: View {
    @Bindable var model: TableDataModel
    @State private var text = ""

    private var ddlLanguage: CodeLanguage {
        if let d = model.session?.sqlDriver?.dialect { return .sql(d) }
        if model.isRedis { return .redis }
        if model.isElasticsearch { return .json }
        return .mongo
    }

    var body: some View {
        VStack(spacing: 0) {
            if let err = model.structureError { ErrorBanner(message: err) }
            CodeEditor(text: $text, language: ddlLanguage, isEditable: false)
            Divider()
            HStack {
                Button(L("Copy")) { Panels.copy(text) }
                Button(L("Open in Query Tab")) {
                    model.session?.openQuery(database: model.ref.database, schema: model.ref.schema, text: text)
                }
                Spacer()
            }
            .padding(8)
        }
        .onAppear { text = model.structure?.ddl ?? "" }
        .onChange(of: model.structure?.ddl) { _, v in text = v ?? "" }
    }
}
