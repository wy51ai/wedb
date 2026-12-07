import SwiftUI
import WeDBCore

struct MainView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 480)
        } detail: {
            VStack(spacing: 0) {
                Divider()
                Group {
                    if let session = app.selectedSession {
                        SessionView(session: session)
                            .id(session.id)
                    } else if let config = app.selectedConfig {
                        ConnectionSummaryView(config: config, session: nil)
                    } else {
                        WelcomeView()
                    }
                }
            }
            .background(HideSplitDividers())
            .inspector(isPresented: $app.showHistory) {
                HistoryView()
                    .inspectorColumnWidth(min: 260, ideal: 340, max: 560)
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        #if DEBUG
        .task { AutoTest.startIfRequested(app) }
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let s = app.selectedSession, s.isConnected {
                    Button { s.openQuery() } label: { Label(L("New Query"), systemImage: "plus.rectangle.on.rectangle") }
                        .help(L("New query tab (⌘T)"))
                    Menu {
                        Button(L("Backup Database…")) { s.openBackup() }
                        Button(L("Restore from Backup…")) { s.openRestore() }
                            .disabled(s.config.readOnly)
                    } label: {
                        Label(L("Backup & Restore"), systemImage: "externaldrive.badge.timemachine")
                    }
                    .help(L("Backup or restore database"))
                    Button { s.openProcesses() } label: { Label(L("Server Activity"), systemImage: "waveform.path.ecg") }
                        .help(L("Server activity / running queries"))
                }
                Button { app.showHistory.toggle() } label: { Label(L("History"), systemImage: "clock.arrow.circlepath") }
                    .help(L("Query history (⇧⌘Y)"))
            }
        }
        .sheet(item: $app.editorRequest) { req in
            ConnectionEditorView(request: req)
        }
        .sheet(item: $app.passwordPrompt) { config in
            PasswordPromptView(config: config)
        }
        .sheet(item: $app.textPrompt) { req in
            TextPromptView(request: req)
        }
        .sheet(item: $app.createTableRequest) { req in
            CreateTableSheet(request: req)
        }
        .sheet(item: $app.createRedisKeyRequest) { req in
            CreateRedisKeySheet(request: req)
        }
        .sheet(item: $app.backupRequest) { req in
            BackupSheet(request: req)
        }
        .sheet(item: $app.restoreRequest) { req in
            RestoreSheet(request: req)
        }
        .alert(app.alert?.title ?? "", isPresented: Binding(get: { app.alert != nil }, set: { if !$0 { app.alert = nil } }), presenting: app.alert) { _ in
            Button(L("OK")) { app.alert = nil }
        } message: { a in
            Text(a.message)
        }
        .confirmationDialog(app.confirm?.title ?? "", isPresented: Binding(get: { app.confirm != nil }, set: { if !$0 { app.confirm = nil } }), presenting: app.confirm) { req in
            Button(req.actionTitle, role: .destructive) {
                app.confirm = nil
                req.action()
            }
            Button(L("Cancel"), role: .cancel) { app.confirm = nil }
        } message: { req in
            Text(req.message)
        }
    }

    private var title: String {
        app.selectedConfig?.displayName ?? "WeDB"
    }

    private var subtitle: String {
        guard let s = app.selectedSession else { return "" }
        switch s.status {
        case .connected: return [s.kind.displayName, s.serverVersion].filter { !$0.isEmpty }.joined(separator: " ") + (s.config.readOnly ? " · " + L("read-only") : "")
        case .connecting: return L("Connecting…")
        case .failed: return L("Connection failed")
        case .disconnected: return L("Disconnected")
        }
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "cylinder.split.1x2")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.tint)
            Text(verbatim: "WeDB").font(.largeTitle.weight(.semibold))
            Text(verbatim: "PostgreSQL · MySQL · MariaDB · SQLite · ClickHouse · MongoDB · Redis · Elasticsearch")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(126), spacing: 12), count: 4), spacing: 12) {
                ForEach(DatabaseKind.allCases) { kind in
                    Button {
                        app.newConnection(kind: kind)
                    } label: {
                        VStack(spacing: 8) {
                            DatabaseIcon(kind: kind, size: 38)
                            Text(kind.displayName).font(.callout).lineLimit(1)
                        }
                        .frame(width: 126, height: 88)
                    }
                    .buttonStyle(.plain)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .frame(maxWidth: 560)
            .padding(.top, 8)
            if !app.store.connections.isEmpty {
                Text(L("Double-click a saved connection in the sidebar to connect.")).font(.callout).foregroundStyle(.secondary)
            }
            if let err = app.store.loadError {
                Text(err).foregroundStyle(.red).font(.callout)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shown for a connection that is not connected (yet).
struct ConnectionSummaryView: View {
    @Environment(AppModel.self) private var app
    let config: ConnectionConfig
    let session: ConnectionSession?

    var body: some View {
        VStack(spacing: 14) {
            DatabaseIcon(kind: config.kind, size: 52)
            Text(config.displayName).font(.title2.weight(.semibold))
            Text(endpoint).foregroundStyle(.secondary).textSelection(.enabled)
            if case .failed(let message) = session?.status {
                ScrollView {
                    Text(message)
                        .font(.callout.monospaced())
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: 520, maxHeight: 140)
                .padding(10)
                .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            if session?.status == .connecting {
                ProgressView(L("Connecting…")).padding(.top, 6)
            } else {
                HStack {
                    Button(L("Edit…")) { app.edit(config) }
                    Button(L("Connect")) { app.open(config) }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
                .padding(.top, 6)
            }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var endpoint: String {
        if config.kind == .sqlite {
            return "SQLite · \(config.database)"
        }
        if !config.uri.isEmpty { return config.uri.replacingOccurrences(of: #"://[^@/]*:[^@/]*@"#, with: "://***@", options: .regularExpression) }
        let user = config.username.isEmpty ? "" : config.username + "@"
        return "\(config.kind.displayName) · \(user)\(config.host):\(String(config.port))\(config.database.isEmpty ? "" : "/" + config.database)"
    }
}

struct SessionView: View {
    @Environment(AppModel.self) private var app
    let session: ConnectionSession

    var body: some View {
        if session.isConnected {
            WorkspaceView(session: session)
        } else {
            ConnectionSummaryView(config: session.config, session: session)
        }
    }
}
