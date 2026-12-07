import SwiftUI
import WeDBCore

struct ConnectionEditorView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let request: EditorRequest
    @State private var config: ConnectionConfig
    @State private var urlText = ""
    @State private var testState: TestState = .idle
    @State private var useURI: Bool
    @State private var portText: String

    enum TestState: Equatable {
        case idle
        case testing
        case success(String)
        case failure(String)
    }

    init(request: EditorRequest) {
        self.request = request
        _config = State(initialValue: request.config)
        _useURI = State(initialValue: !request.config.uri.isEmpty)
        _portText = State(initialValue: String(request.config.port))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                DatabaseIcon(kind: config.kind, size: 30)
                Text(request.isNew ? L("New Connection") : L("Edit Connection")).font(.title3.weight(.semibold))
                Spacer()
                Picker("", selection: kindBinding) {
                    ForEach(DatabaseKind.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 170)
                .disabled(!request.isNew)
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 10)

            Form {
                Section {
                    HStack {
                        TextField(L("Paste a connection URL"), text: $urlText, prompt: Text(placeholderURL))
                            .onSubmit(importURL)
                        Button(L("Import"), action: importURL)
                            .disabled(urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } header: {
                    Text(L("Quick Fill"))
                }

                Section(L("General")) {
                    TextField(L("Name"), text: $config.name, prompt: Text(defaultName))
                    TextField(L("Group"), text: $config.group, prompt: Text(L("None")))
                    Picker(L("Color"), selection: $config.colorTag) {
                        ForEach(ConnectionColor.allCases) { c in
                            HStack {
                                if let color = c.color { Image(systemName: "circle.fill").foregroundStyle(color) }
                                Text(c.label)
                            }
                            .tag(c.rawValue)
                        }
                    }
                }

                Section(config.kind.isFileBased ? L("Database File") : L("Server")) {
                    if config.kind.isFileBased {
                        HStack(spacing: 6) {
                            TextField(L("File path"), text: $config.database, prompt: Text(verbatim: "/path/to/database.db"))
                                .font(.body.monospaced())
                            Button(L("Browse…")) {
                                if let url = Panels.open(extensions: ["db", "sqlite", "sqlite3"]) {
                                    config.database = url.path
                                    if config.name.isEmpty { config.name = url.lastPathComponent }
                                }
                            }
                            Button(L("New…")) {
                                Panels.save(name: "database", ext: "sqlite") { url in
                                    config.database = url.path
                                    if config.name.isEmpty { config.name = url.lastPathComponent }
                                }
                            }
                        }
                        Text(L("Select an existing .db / .sqlite file, create a new one, or enter :memory:.")).font(.caption).foregroundStyle(.secondary)
                    } else {
                        if config.kind == .mongodb {
                            Toggle(L("Use connection string (replica set, SRV, options)"), isOn: $useURI)
                        }
                        if useURI && config.kind == .mongodb {
                            TextField(L("URI"), text: $config.uri, prompt: Text("mongodb+srv://cluster0.example.net/?retryWrites=true"), axis: .vertical)
                                .lineLimit(1...4)
                                .font(.body.monospaced())
                        } else {
                            TextField(L("Host"), text: $config.host, prompt: Text("127.0.0.1"))
                            TextField(L("Port"), text: $portText, prompt: Text(String(config.kind.defaultPort)))
                                .onChange(of: portText) { _, v in
                                    if let p = Int(v.filter(\.isNumber)) { config.port = p }
                                }
                        }
                        TextField(L("User"), text: $config.username, prompt: Text(config.kind.defaultUser.isEmpty ? L("Optional") : config.kind.defaultUser))
                        SecureField(L("Password"), text: $config.password)
                        Toggle(L("Save password in Keychain"), isOn: $config.savePassword)
                        if config.kind != .elasticsearch {
                            TextField(databaseFieldLabel, text: $config.database, prompt: Text(databaseFieldPrompt))
                        }
                        if config.kind == .mongodb {
                            TextField(L("Auth database"), text: $config.authSource, prompt: Text(verbatim: "admin"))
                        }
                    }
                }

                Section(L("Security & Options")) {
                    if !config.kind.isFileBased {
                        Picker(L("SSL / TLS"), selection: $config.sslMode) {
                            ForEach(SSLMode.allCases) { Text($0.displayName).tag($0) }
                        }
                        Stepper(L("Connect timeout: {0}s", config.connectTimeout), value: $config.connectTimeout, in: 2...120)
                    }
                    Toggle(L("Read-only (block writes from the data editor and queries)"), isOn: $config.readOnly)
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack(spacing: 10) {
                Button {
                    test()
                } label: {
                    Label(L("Test"), systemImage: "bolt.horizontal")
                }
                .disabled(testState == .testing)
                testStatusView
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Save")) { save(connect: false) }
                Button(L("Save & Connect")) { save(connect: true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 600, height: 700)
    }

    @ViewBuilder
    private var testStatusView: some View {
        switch testState {
        case .idle: EmptyView()
        case .testing: ProgressView().controlSize(.small)
        case .success(let v):
            Label(v, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).lineLimit(1).font(.callout).help(v)
        case .failure(let e):
            Label(e, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red).lineLimit(2).font(.callout).help(e)
                .textSelection(.enabled)
        }
    }

    private var kindBinding: Binding<DatabaseKind> {
        Binding(get: { config.kind }, set: { newKind in
            let oldKind = config.kind
            config.kind = newKind
            if config.port == oldKind.defaultPort { config.port = newKind.defaultPort; portText = String(newKind.defaultPort) }
            if config.username == oldKind.defaultUser { config.username = newKind.defaultUser }
            if newKind != .mongodb { useURI = false }
        })
    }

    private var databaseFieldLabel: String {
        switch config.kind {
        case .mongodb: return L("Default database")
        case .redis: return L("Database index")
        default: return L("Database")
        }
    }

    private var databaseFieldPrompt: String {
        switch config.kind {
        case .postgres: return "postgres"
        case .clickhouse: return "default"
        case .redis: return "0"
        default: return L("Optional")
        }
    }

    private var placeholderURL: String {
        switch config.kind {
        case .postgres: return "postgresql://user:pass@host:5432/db"
        case .mysql: return "mysql://user:pass@host:3306/db"
        case .mariadb: return "mariadb://user:pass@host:3306/db"
        case .sqlite: return "sqlite:///path/to/database.db"
        case .clickhouse: return "clickhouse://default:pass@host:8123/default"
        case .mongodb: return "mongodb://user:pass@host:27017/db"
        case .redis: return "redis://:pass@host:6379/0"
        case .elasticsearch: return "elasticsearch://user:pass@host:9200"
        }
    }

    private var defaultName: String {
        if config.kind.isFileBased {
            let p = config.database.trimmingCharacters(in: .whitespacesAndNewlines)
            if p.isEmpty { return "SQLite" }
            if p == ":memory:" { return ":memory:" }
            return URL(fileURLWithPath: p).lastPathComponent
        }
        return "\(config.host.isEmpty ? "localhost" : config.host)\(config.database.isEmpty ? "" : "/" + config.database)"
    }

    private func importURL() {
        guard let parsed = ConnectionURLParser.parse(urlText) else {
            testState = .failure(L("Unrecognized URL. Supported schemes: postgresql://, mysql://, mariadb://, sqlite://, clickhouse://, mongodb://, redis://, elasticsearch://."))
            return
        }
        if !request.isNew && parsed.kind != config.kind {
            testState = .failure(L("URL is for {0}; this connection is {1}.", parsed.kind.displayName, config.kind.displayName))
            return
        }
        let keep = config
        config = parsed
        config.id = keep.id
        config.createdAt = keep.createdAt
        config.group = keep.group
        config.colorTag = keep.colorTag
        config.readOnly = keep.readOnly
        if !keep.name.isEmpty { config.name = keep.name }
        useURI = !parsed.uri.isEmpty
        portText = String(config.port)
        urlText = ""
        testState = .idle
    }

    private func normalized() -> ConnectionConfig {
        var c = config
        if !useURI || c.kind != .mongodb { c.uri = "" }
        c = ConnectionURLParser.sanitizingURICredentials(c)
        if c.kind.isFileBased {
            c.host = ""
            c.port = 0
            c.username = ""
            c.password = ""
            c.savePassword = false
            c.database = c.database.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            c.host = c.host.trimmingCharacters(in: .whitespaces)
            if c.host.isEmpty && c.uri.isEmpty { c.host = "127.0.0.1" }
        }
        c.name = c.name.trimmingCharacters(in: .whitespaces)
        if c.name.isEmpty { c.name = defaultName }
        c.group = c.group.trimmingCharacters(in: .whitespaces)
        return c
    }

    private func test() {
        let c = normalized()
        testState = .testing
        Task {
            let driver = DriverFactory.make(c)
            do {
                try await driver.connect()
                let v = (try? await driver.serverVersion()) ?? ""
                await driver.disconnect()
                testState = .success(L("Connected · {0} {1}", c.kind.displayName, v))
            } catch {
                await driver.disconnect()
                testState = .failure(error.localizedDescription)
            }
        }
    }

    private func save(connect: Bool) {
        let c = normalized()
        app.configSaved(c)
        dismiss()
        if connect {
            app.selectedConnectionID = c.id
            app.connect(c, password: c.password)
        }
    }
}
