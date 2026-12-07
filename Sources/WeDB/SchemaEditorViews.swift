import SwiftUI
import WeDBCore

// MARK: - Live SQL preview box

struct DDLPreviewBox: View {
    let statements: [String]
    let dialect: SQLDialect
    var height: CGFloat = 92

    private var previewText: String {
        statements.map { $0.hasSuffix(";") ? $0 : $0 + ";" }.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(L("SQL Preview")).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                if !statements.isEmpty {
                    Button {
                        Panels.copy(previewText)
                    } label: {
                        Label(L("Copy SQL"), systemImage: "doc.on.doc").font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }
            if statements.isEmpty {
                Text(L("No changes yet"))
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: height, alignment: .topLeading)
                    .padding(8)
                    .background(Color(nsColor: .textBackgroundColor))
                    .border(Color(nsColor: .separatorColor))
            } else {
                CodeEditor(text: .constant(previewText), language: .sql(dialect), isEditable: false, showLineNumbers: false)
                    .frame(height: height)
                    .border(Color(nsColor: .separatorColor))
            }
        }
    }
}

// MARK: - Add / Edit Column

struct ColumnEditorRequest: Identifiable {
    let id = UUID()
    var existing: ColumnInfo?
}

struct ColumnEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: TableDataModel
    let dialect: SQLDialect
    let existing: ColumnInfo?

    @State private var draft: ColumnDraft
    @State private var error: String?
    @State private var saving = false

    init(model: TableDataModel, dialect: SQLDialect, existing: ColumnInfo?) {
        self.model = model
        self.dialect = dialect
        self.existing = existing
        if let existing {
            _draft = State(initialValue: ColumnDraft.from(existing, dialect: dialect))
        } else {
            let defaultType: String
            switch dialect {
            case .postgres: defaultType = "text"
            case .mysql: defaultType = "VARCHAR(255)"
            case .sqlite: defaultType = "TEXT"
            case .clickhouse: defaultType = "String"
            }
            _draft = State(initialValue: ColumnDraft(name: "", dataType: defaultType, nullable: true))
        }
    }

    private var statements: [String] {
        if let existing {
            return SQLSchemaBuilder.alterColumn(from: existing, to: draft, table: model.ref, dialect: dialect)
        }
        return SQLSchemaBuilder.addColumn(draft, table: model.ref, dialect: dialect)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(existing == nil ? L("Add Column") : L("Edit Column")).font(.headline)
                Spacer()
                Text(verbatim: model.ref.displayName).font(.callout).foregroundStyle(.secondary)
            }

            Form {
                TextField(L("Name"), text: $draft.name, prompt: Text(L("Column name")))
                if dialect == .sqlite && existing != nil {
                    Text(L("SQLite only supports renaming columns in place; changing type or nullability requires recreating the table."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 6) {
                        TextField(L("Type"), text: $draft.dataType, prompt: Text(verbatim: dialect == .clickhouse ? "String" : (dialect == .postgres ? "varchar(255)" : "VARCHAR(255)")))
                            .font(.body.monospaced())
                        Menu {
                            ForEach(SQLSchemaBuilder.suggestedTypes(for: dialect), id: \.self) { t in
                                Button(t) { draft.dataType = t }
                            }
                        } label: {
                            Image(systemName: "chevron.down.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(L("Common types"))
                    }
                    Toggle(L("Allow NULL"), isOn: $draft.nullable)
                    TextField(
                        L("Default"),
                        text: $draft.defaultValue,
                        prompt: Text(L("SQL expression, e.g. {0}", dialect == .postgres ? "0, 'active', now()" : "0, 'active', CURRENT_TIMESTAMP"))
                    )
                    .font(.body.monospaced())
                    if dialect == .mysql {
                        Toggle(L("Auto-increment"), isOn: $draft.autoIncrement)
                    }
                    if dialect != .sqlite {
                        TextField(L("Comment"), text: $draft.comment, prompt: Text(L("Optional")))
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            DDLPreviewBox(statements: statements, dialect: dialect, height: 86)

            if let error {
                ErrorBanner(message: error)
            }

            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(existing == nil ? L("Add") : L("Apply")) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(statements.isEmpty || saving)
            }
        }
        .padding(18)
        .frame(width: 540)
    }

    private func submit() {
        let stmts = statements
        guard !stmts.isEmpty else { return }
        saving = true
        error = nil
        Task {
            do {
                try await model.applyStructureDDL(stmts)
                dismiss()
            } catch let e {
                error = e.localizedDescription
            }
            saving = false
        }
    }
}

// MARK: - Add SQL Index

struct IndexEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: TableDataModel
    let dialect: SQLDialect

    @State private var name = ""
    @State private var selectedColumns: [String] = []
    @State private var isUnique = false
    @State private var method = ""
    @State private var error: String?
    @State private var saving = false

    private var availableColumns: [String] {
        (model.structure?.columns.map(\.name) ?? []).filter { !selectedColumns.contains($0) }
    }

    private var suggestedName: String {
        let cols = selectedColumns.isEmpty ? "col" : selectedColumns.joined(separator: "_")
        return "idx_\(model.ref.name)_\(cols)"
    }

    private var statements: [String] {
        SQLSchemaBuilder.createIndex(
            IndexDraft(name: name, columns: selectedColumns, isUnique: isUnique, method: method),
            table: model.ref,
            dialect: dialect
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("Add Index")).font(.headline)
                Spacer()
                Text(verbatim: model.ref.displayName).font(.callout).foregroundStyle(.secondary)
            }

            Form {
                TextField(L("Name"), text: $name, prompt: Text(verbatim: suggestedName))
                Toggle(L("Unique"), isOn: $isUnique)
                if dialect == .postgres {
                    Picker(L("Method"), selection: $method) {
                        Text(L("Default")).tag("")
                        ForEach(SQLSchemaBuilder.postgresIndexMethods.filter { !$0.isEmpty }, id: \.self) { m in
                            Text(verbatim: m).tag(m)
                        }
                    }
                }
                LabeledContent(L("Columns")) {
                    VStack(alignment: .leading, spacing: 6) {
                        if selectedColumns.isEmpty {
                            Text(L("Select one or more columns")).font(.caption).foregroundStyle(.secondary)
                        } else {
                            FlowColumnsView(columns: selectedColumns) { col in
                                selectedColumns.removeAll { $0 == col }
                            }
                        }
                        if !availableColumns.isEmpty {
                            Menu(L("Add Column…")) {
                                ForEach(availableColumns, id: \.self) { col in
                                    Button(col) { selectedColumns.append(col) }
                                }
                            }
                            .fixedSize()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            DDLPreviewBox(statements: statements, dialect: dialect, height: 76)

            if let error {
                ErrorBanner(message: error)
            }

            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Create")) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(statements.isEmpty || saving)
            }
        }
        .padding(18)
        .frame(width: 520)
    }

    private func submit() {
        let stmts = statements
        guard !stmts.isEmpty else { return }
        saving = true
        error = nil
        Task {
            do {
                try await model.applyStructureDDL(stmts)
                dismiss()
            } catch let e {
                error = e.localizedDescription
            }
            saving = false
        }
    }
}

struct FlowColumnsView: View {
    let columns: [String]
    let onRemove: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(columns, id: \.self) { col in
                    HStack(spacing: 4) {
                        Text(col).font(.callout.monospaced())
                        Button { onRemove(col) } label: {
                            Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
                }
            }
        }
    }
}

// MARK: - Add MongoDB Index

struct MongoIndexEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: TableDataModel

    @State private var keys: [MongoIndexKeyDraft] = [MongoIndexKeyDraft(field: "", direction: 1)]
    @State private var name = ""
    @State private var isUnique = false
    @State private var error: String?
    @State private var saving = false

    private var knownFields: [String] {
        (model.structure?.columns.map(\.name) ?? []).filter { $0 != "_id" }
    }

    private var canSubmit: Bool {
        keys.contains { !$0.field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("Add Index")).font(.headline)
                Spacer()
                Text(verbatim: model.ref.displayName).font(.callout).foregroundStyle(.secondary)
            }

            Form {
                TextField(L("Name"), text: $name, prompt: Text(L("Optional")))
                Toggle(L("Unique"), isOn: $isUnique)
                Section(L("Index Fields")) {
                    ForEach($keys) { $item in
                        HStack(spacing: 6) {
                            TextField(L("Field"), text: $item.field, prompt: Text(L("Field name")))
                                .font(.body.monospaced())
                            if !knownFields.isEmpty {
                                Menu {
                                    ForEach(knownFields, id: \.self) { f in
                                        Button(f) { item.field = f }
                                    }
                                } label: {
                                    Image(systemName: "chevron.down.circle")
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                            }
                            Picker("", selection: $item.direction) {
                                Text(L("Asc (1)")).tag(Int32(1))
                                Text(L("Desc (-1)")).tag(Int32(-1))
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 140)
                            Button {
                                keys.removeAll { $0.id == item.id }
                            } label: {
                                Image(systemName: "minus.circle").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .disabled(keys.count <= 1)
                        }
                    }
                    Button {
                        keys.append(MongoIndexKeyDraft(field: "", direction: 1))
                    } label: {
                        Label(L("Add Field"), systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            if let error {
                ErrorBanner(message: error)
            }

            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Create")) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit || saving)
            }
        }
        .padding(18)
        .frame(width: 500)
    }

    private func submit() {
        saving = true
        error = nil
        Task {
            do {
                try await model.addMongoIndex(keys: keys, name: name, unique: isUnique)
                dismiss()
            } catch let e {
                error = e.localizedDescription
            }
            saving = false
        }
    }
}

// MARK: - Add Foreign Key

struct ForeignKeyEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: TableDataModel
    let dialect: SQLDialect

    @State private var name = ""
    @State private var localColumnsText = ""
    @State private var referencedTable = ""
    @State private var referencedColumnsText = "id"
    @State private var referencedTableColumns: [String] = []
    @State private var onUpdate = "NO ACTION"
    @State private var onDelete = "NO ACTION"
    @State private var error: String?
    @State private var saving = false

    private var tableColumns: [String] { model.structure?.columns.map(\.name) ?? [] }
    private var siblingTables: [String] { model.session?.siblingTableNames(for: model.ref) ?? [] }

    private var parsedLocalCols: [String] {
        localColumnsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private var parsedRefCols: [String] {
        referencedColumnsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private var suggestedName: String {
        let cols = parsedLocalCols.isEmpty ? "col" : parsedLocalCols.joined(separator: "_")
        return "fk_\(model.ref.name)_\(cols)"
    }

    private var statements: [String] {
        SQLSchemaBuilder.addForeignKey(
            ForeignKeyDraft(
                name: name,
                columns: parsedLocalCols,
                referencedTable: referencedTable,
                referencedColumns: parsedRefCols,
                onUpdate: onUpdate,
                onDelete: onDelete
            ),
            table: model.ref,
            dialect: dialect
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("Add Foreign Key")).font(.headline)
                Spacer()
                Text(verbatim: model.ref.displayName).font(.callout).foregroundStyle(.secondary)
            }

            Form {
                TextField(L("Name"), text: $name, prompt: Text(verbatim: suggestedName))
                HStack(spacing: 6) {
                    TextField(L("Column(s)"), text: $localColumnsText, prompt: Text(L("Comma-separated column names")))
                        .font(.body.monospaced())
                    if !tableColumns.isEmpty {
                        Menu {
                            ForEach(tableColumns, id: \.self) { col in
                                Button(col) { localColumnsText = col }
                            }
                        } label: {
                            Image(systemName: "chevron.down.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    }
                }
                HStack(spacing: 6) {
                    TextField(L("Referenced Table"), text: $referencedTable, prompt: Text(L("Table name")))
                        .font(.body.monospaced())
                        .onChange(of: referencedTable) { _, newTable in
                            loadReferencedColumns(for: newTable)
                        }
                    if !siblingTables.isEmpty {
                        Menu {
                            ForEach(siblingTables, id: \.self) { t in
                                Button(t) { referencedTable = t }
                            }
                        } label: {
                            Image(systemName: "chevron.down.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    }
                }
                HStack(spacing: 6) {
                    TextField(L("Referenced Column(s)"), text: $referencedColumnsText, prompt: Text(verbatim: "id"))
                        .font(.body.monospaced())
                    if !referencedTableColumns.isEmpty {
                        Menu {
                            ForEach(referencedTableColumns, id: \.self) { col in
                                Button(col) { referencedColumnsText = col }
                            }
                        } label: {
                            Image(systemName: "chevron.down.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    }
                }
                Picker(L("On Update"), selection: $onUpdate) {
                    ForEach(SQLSchemaBuilder.fkActions, id: \.self) { a in Text(verbatim: a).tag(a) }
                }
                Picker(L("On Delete"), selection: $onDelete) {
                    ForEach(SQLSchemaBuilder.fkActions, id: \.self) { a in Text(verbatim: a).tag(a) }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            DDLPreviewBox(statements: statements, dialect: dialect, height: 76)

            if let error {
                ErrorBanner(message: error)
            }

            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Add")) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(statements.isEmpty || saving)
            }
        }
        .padding(18)
        .frame(width: 540)
        .onAppear {
            if localColumnsText.isEmpty, let first = tableColumns.first(where: { !$0.isEmpty }) {
                localColumnsText = first
            }
        }
    }

    private func loadReferencedColumns(for tableName: String) {
        let trimmed = tableName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let session = model.session else { referencedTableColumns = []; return }
        let parts = trimmed.split(separator: ".", maxSplits: 1).map(String.init)
        let ref: TableRef
        if parts.count == 2 {
            ref = TableRef(
                database: dialect == .mysql ? parts[0] : model.ref.database,
                schema: dialect == .postgres ? parts[0] : nil,
                name: parts[1],
                kind: .table
            )
        } else {
            ref = TableRef(database: model.ref.database, schema: model.ref.schema, name: trimmed, kind: .table)
        }
        let driver = session.driver
        Task {
            if let st = try? await driver.structure(of: ref) {
                referencedTableColumns = st.columns.map(\.name)
                if let pk = st.primaryKey.first {
                    referencedColumnsText = pk
                }
            }
        }
    }

    private func submit() {
        let stmts = statements
        guard !stmts.isEmpty else { return }
        saving = true
        error = nil
        Task {
            do {
                try await model.applyStructureDDL(stmts)
                dismiss()
            } catch let e {
                error = e.localizedDescription
            }
            saving = false
        }
    }
}

// MARK: - Create Table

struct CreateTableSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: CreateTableRequest

    @State private var draft: TableDraft
    @State private var error: String?
    @State private var saving = false

    private var dialect: SQLDialect { request.session.sqlDriver?.dialect ?? .postgres }

    init(request: CreateTableRequest) {
        self.request = request
        let d = request.session.sqlDriver?.dialect ?? .postgres
        let secondType: String
        switch d {
        case .postgres: secondType = "text"
        case .mysql: secondType = "VARCHAR(255)"
        case .sqlite: secondType = "TEXT"
        case .clickhouse: secondType = "String"
        }
        _draft = State(initialValue: TableDraft(
            name: "",
            columns: [
                SQLSchemaBuilder.defaultPrimaryKeyColumn(for: d),
                ColumnDraft(name: "name", dataType: secondType, nullable: false),
            ],
            comment: ""
        ))
    }

    private var targetLabel: String {
        if let s = request.schema, !s.isEmpty { return "\(request.database).\(s)" }
        return request.database
    }

    private var statements: [String] {
        SQLSchemaBuilder.createTable(draft, database: request.database, schema: request.schema, dialect: dialect)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("New Table")).font(.headline)
                Spacer()
                Text(verbatim: targetLabel).font(.callout).foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                TextField(L("Table name"), text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                TextField(L("Comment (optional)"), text: $draft.comment)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(verbatim: "PK").frame(width: 24, alignment: .center)
                    Text(L("Name")).frame(width: 140, alignment: .leading)
                    Text(L("Type")).frame(width: 150, alignment: .leading)
                    Text(verbatim: "NULL").frame(width: 36, alignment: .center)
                    if dialect == .mysql || dialect == .sqlite {
                        Text(verbatim: "AI").frame(width: 26, alignment: .center).help(L("Auto-increment"))
                    }
                    Text(L("Default")).frame(width: 110, alignment: .leading)
                    Text(L("Comment")).frame(maxWidth: .infinity, alignment: .leading)
                    Spacer().frame(width: 24)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.4))

                Divider()

                ScrollView {
                    VStack(spacing: 6) {
                        ForEach($draft.columns) { $col in
                            HStack(spacing: 8) {
                                Button {
                                    col.isPrimaryKey.toggle()
                                    if col.isPrimaryKey { col.nullable = false }
                                } label: {
                                    Image(systemName: col.isPrimaryKey ? "key.fill" : "key")
                                        .foregroundStyle(col.isPrimaryKey ? .yellow : .secondary)
                                }
                                .buttonStyle(.borderless)
                                .frame(width: 24)
                                .help(L("Primary key"))

                                TextField("", text: $col.name, prompt: Text(L("Column")))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout.monospaced())
                                    .frame(width: 140)

                                HStack(spacing: 2) {
                                    TextField("", text: $col.dataType, prompt: Text(L("Type")))
                                        .textFieldStyle(.roundedBorder)
                                        .font(.callout.monospaced())
                                    Menu {
                                        ForEach(SQLSchemaBuilder.suggestedTypes(for: dialect), id: \.self) { t in
                                            Button(t) { col.dataType = t }
                                        }
                                    } label: {
                                        Image(systemName: "chevron.down")
                                            .font(.caption2)
                                            .frame(width: 14, height: 18)
                                    }
                                    .menuStyle(.borderlessButton)
                                    .menuIndicator(.hidden)
                                    .fixedSize()
                                }
                                .frame(width: 150)

                                Toggle("", isOn: $col.nullable)
                                    .labelsHidden()
                                    .toggleStyle(.checkbox)
                                    .disabled(col.isPrimaryKey)
                                    .frame(width: 36)

                                if dialect == .mysql || dialect == .sqlite {
                                    Toggle("", isOn: $col.autoIncrement)
                                        .labelsHidden()
                                        .toggleStyle(.checkbox)
                                        .frame(width: 26)
                                }

                                TextField("", text: $col.defaultValue, prompt: Text(L("Default")))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout.monospaced())
                                    .frame(width: 110)

                                TextField("", text: $col.comment, prompt: Text(L("Optional")))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout)
                                    .frame(maxWidth: .infinity)

                                Button {
                                    draft.columns.removeAll { $0.id == col.id }
                                } label: {
                                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                                .disabled(draft.columns.count <= 1)
                                .frame(width: 24)
                            }
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 160, maxHeight: 240)

                Divider()

                HStack {
                    Button {
                        let t: String
                        switch dialect {
                        case .postgres: t = "text"
                        case .mysql: t = "VARCHAR(255)"
                        case .sqlite: t = "TEXT"
                        case .clickhouse: t = "String"
                        }
                        draft.columns.append(ColumnDraft(name: "", dataType: t, nullable: true))
                    } label: {
                        Label(L("Add Column"), systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .border(Color(nsColor: .separatorColor))

            DDLPreviewBox(statements: statements, dialect: dialect, height: 116)

            if let error {
                ErrorBanner(message: error)
            }

            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Create Table")) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(statements.isEmpty || saving)
            }
        }
        .padding(18)
        .frame(width: 780)
    }

    private func submit() {
        saving = true
        error = nil
        Task {
            do {
                try await request.session.executeCreateTable(draft, database: request.database, schema: request.schema)
                dismiss()
            } catch let e {
                error = e.localizedDescription
            }
            saving = false
        }
    }
}

// MARK: - Create Redis Key

struct CreateRedisKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: CreateRedisKeyRequest

    @State private var key = ""
    @State private var type = "string"
    @State private var field = ""
    @State private var scoreText = "0"
    @State private var value = ""
    @State private var ttlText = ""
    @State private var error: String?
    @State private var saving = false

    private let keyTypes = ["string", "hash", "list", "set", "zset"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("New Key")).font(.headline)
                Spacer()
                Text(verbatim: request.database).font(.callout).foregroundStyle(.secondary)
            }

            Form {
                TextField(L("Key"), text: $key, prompt: Text(verbatim: "user:1"))
                    .font(.body.monospaced())
                Picker(L("Type"), selection: $type) {
                    ForEach(keyTypes, id: \.self) { t in Text(verbatim: t).tag(t) }
                }
                if type == "hash" {
                    TextField(L("Field"), text: $field, prompt: Text(L("Field name")))
                        .font(.body.monospaced())
                }
                if type == "zset" {
                    TextField(L("Score"), text: $scoreText, prompt: Text(verbatim: "0"))
                        .font(.body.monospaced())
                }
                TextField(L("Value"), text: $value, axis: .vertical)
                    .lineLimit(2...6)
                    .font(.body.monospaced())
                TextField(L("TTL (seconds)"), text: $ttlText, prompt: Text(L("Optional (empty = no expiry)")))
                    .font(.body.monospaced())
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            if let error {
                ErrorBanner(message: error)
            }

            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Create")) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving)
            }
        }
        .padding(18)
        .frame(width: 480)
    }

    private func submit() {
        saving = true
        error = nil
        let ttl = Int(ttlText.trimmingCharacters(in: .whitespaces))
        let score = Double(scoreText.trimmingCharacters(in: .whitespaces)) ?? 0
        Task {
            do {
                try await request.session.executeCreateRedisKey(
                    database: request.database,
                    key: key,
                    type: type,
                    value: value,
                    field: field,
                    score: score,
                    ttl: ttl
                )
                dismiss()
            } catch let e {
                error = e.localizedDescription
            }
            saving = false
        }
    }
}
