import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WeDBCore

// MARK: - Requests

struct BackupRequest: Identifiable {
    let id = UUID()
    var session: ConnectionSession
    var initialDatabase: String
    var initialSchema: String?
    var preselectedObject: DBObject?
}

struct RestoreRequest: Identifiable {
    let id = UUID()
    var session: ConnectionSession
    var initialDatabase: String
    var initialSchema: String?
}

// MARK: - Helpers

private func formatByteCount(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func formatDuration(_ seconds: TimeInterval) -> String {
    if seconds < 1 {
        return String(format: "%.0f ms", seconds * 1000)
    }
    if seconds < 60 {
        return String(format: "%.1f s", seconds)
    }
    let m = Int(seconds) / 60
    let s = Int(seconds) % 60
    return "\(m)m \(s)s"
}

private func saveBackupPanel(suggestedFilename: String, allowedExtension: String) -> URL? {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = suggestedFilename
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false
    if let type = UTType(filenameExtension: allowedExtension) {
        panel.allowedContentTypes = [type]
        panel.allowsOtherFileTypes = true
    }
    return panel.runModal() == .OK ? panel.url : nil
}

// MARK: - Backup Sheet

struct BackupSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: BackupRequest

    private enum Phase {
        case configure
        case running(BackupProgress)
        case done(BackupSummary)
        case failed(String)
    }

    @State private var phase: Phase = .configure
    @State private var database: String
    @State private var schema: String // "" means all user schemas (PostgreSQL)
    @State private var availableSchemas: [String] = []
    @State private var format: BackupFormat
    @State private var compress = false
    @State private var includeStructure = true
    @State private var includeData = true
    @State private var includeDrop = false
    @State private var wrapInTransaction = true
    @State private var destinationURL: URL?

    @State private var objects: [DBObject] = []
    @State private var selectedObjectIDs: Set<String> = []
    @State private var loadingObjects = false
    @State private var loadError: String?
    @State private var searchText = ""

    @State private var runningTask: Task<Void, Never>?

    init(request: BackupRequest) {
        self.request = request
        _database = State(initialValue: request.initialDatabase)
        _schema = State(initialValue: request.initialSchema ?? "")
        let initialFormat: BackupFormat = (request.preselectedObject != nil && request.session.kind == .sqlite)
            ? .sql
            : BackupFormat.defaultFormat(for: request.session.kind)
        _format = State(initialValue: initialFormat)
    }

    private var databaseChoices: [String] {
        let names = request.session.databaseNames
        if database.isEmpty || names.contains(database) { return names }
        return [database] + names
    }

    private var schemaChoices: [String] {
        if schema.isEmpty || availableSchemas.contains(schema) { return availableSchemas }
        return [schema] + availableSchemas
    }

    private var kind: DatabaseKind { request.session.kind }
    private var supportedFormats: [BackupFormat] { BackupFormat.supported(for: kind) }
    private var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    private var sheetTitle: String {
        if let obj = request.preselectedObject {
            return L("Backup “{0}”", obj.name)
        }
        if let s = request.initialSchema, !s.isEmpty {
            return L("Backup Schema “{0}”", s)
        }
        return L("Backup Database")
    }

    private var filteredObjects: [DBObject] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return objects }
        return objects.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || ($0.schema?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    private var effectiveExtension: String {
        format.fileExtension + (compress && format.supportsCompression ? ".gz" : "")
    }

    private var currentOptions: BackupOptions {
        let chosenObjects: [DBObject]? = format.supportsObjectSelection
            ? objects.filter { selectedObjectIDs.contains($0.id) }
            : nil
        return BackupOptions(
            database: database,
            schema: (kind == .postgres && !schema.isEmpty) ? schema : nil,
            objects: chosenObjects,
            format: format,
            compress: compress && format.supportsCompression,
            includeStructure: includeStructure,
            includeData: includeData,
            includeDrop: includeDrop,
            wrapInTransaction: wrapInTransaction && kind != .clickhouse
        )
    }

    private var canStart: Bool {
        if format.supportsStructureDataOptions && !includeStructure && !includeData { return false }
        if format.supportsObjectSelection {
            if loadingObjects { return false }
            if !objects.isEmpty && selectedObjectIDs.isEmpty { return false }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            switch phase {
            case .configure:
                configureBody
            case .running(let progress):
                runningBody(progress)
            case .done(let summary):
                doneBody(summary)
            case .failed(let message):
                failedBody(message)
            }
            Divider()
            footer
        }
        .padding(18)
        .frame(width: 560)
        .interactiveDismissDisabled(isRunning)
        .task {
            await loadSchemasAndObjects(applyPreselection: true)
        }
        .onChange(of: database) { _, _ in
            schema = ""
            destinationURL = nil
            Task { await loadSchemasAndObjects(applyPreselection: false) }
        }
        .onChange(of: schema) { _, _ in
            destinationURL = nil
            Task { await loadObjectsOnly(applyPreselection: false) }
        }
        .onChange(of: format) { _, newFmt in
            if !newFmt.supportsCompression { compress = false }
            updateDestinationExtension()
        }
        .onChange(of: compress) { _, _ in
            updateDestinationExtension()
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            DatabaseIcon(kind: kind, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(sheetTitle).font(.headline)
                Text(verbatim: "\(request.session.config.displayName) · \(kind.displayName)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    // MARK: Configure

    private var configureBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                if !databaseChoices.isEmpty && kind != .elasticsearch {
                    Picker(L("Database"), selection: $database) {
                        ForEach(databaseChoices, id: \.self) { db in
                            Text(verbatim: db).tag(db)
                        }
                    }
                }
                if kind == .postgres {
                    Picker(L("Schema"), selection: $schema) {
                        Text(L("All User Schemas")).tag("")
                        ForEach(schemaChoices, id: \.self) { s in
                            Text(verbatim: s).tag(s)
                        }
                    }
                }
                if supportedFormats.count > 1 {
                    Picker(L("Format"), selection: $format) {
                        ForEach(supportedFormats) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                } else {
                    LabeledContent(L("Format")) {
                        Text(format.displayName).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.columns)

            if format == .sqliteBinary {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.blue)
                    Text(L("Creates a consistent binary snapshot via SQLite's online backup API. Safe while connected and preserves all tables, indexes, views, triggers, and WAL data."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            } else {
                optionsSection
            }

            if format.supportsObjectSelection {
                objectsSection
            }

            destinationSection
        }
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Options")).font(.subheadline.weight(.medium))
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 6) {
                if format.supportsStructureDataOptions {
                    Toggle(structureOptionTitle, isOn: $includeStructure)
                    Toggle(dataOptionTitle, isOn: $includeData)
                }
                Toggle(kind == .redis ? L("Include DEL before write") : L("Include DROP statements"), isOn: $includeDrop)
                if format.supportsTransactionOption && kind != .clickhouse {
                    Toggle(L("Wrap in transaction"), isOn: $wrapInTransaction)
                }
                if format.supportsCompression {
                    Toggle(L("Compress with Gzip (.gz)"), isOn: $compress)
                }
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private var structureOptionTitle: String {
        switch kind {
        case .mongodb: return L("Include options & indexes")
        case .elasticsearch: return L("Include mappings & settings")
        default: return L("Include structure (DDL)")
        }
    }

    private var dataOptionTitle: String {
        switch kind {
        case .mongodb, .elasticsearch: return L("Include documents")
        default: return L("Include data (INSERT)")
        }
    }

    private var objectsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(objectsTitle).font(.subheadline.weight(.medium))
                Text(L("{0} / {1} selected", selectedObjectIDs.count, objects.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                TextField(L("Filter"), text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 140)
                Button(L("All")) {
                    for o in filteredObjects { selectedObjectIDs.insert(o.id) }
                }
                .buttonStyle(.borderless)
                .font(.caption)
                Button(L("None")) {
                    for o in filteredObjects { selectedObjectIDs.remove(o.id) }
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }

            Group {
                if loadingObjects {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L("Loading objects…")).font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 150)
                } else if let loadError {
                    Text(loadError)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .padding(10)
                        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
                } else if objects.isEmpty {
                    Text(L("No objects found in this database."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 150)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(filteredObjects) { obj in
                                objectRow(obj)
                            }
                        }
                        .padding(6)
                    }
                    .frame(height: 165)
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private var objectsTitle: String {
        switch kind {
        case .mongodb: return L("Collections")
        case .redis: return L("Keys")
        case .elasticsearch: return L("Indices")
        default: return L("Tables & Views")
        }
    }

    private func objectRow(_ obj: DBObject) -> some View {
        let isOn = Binding(
            get: { selectedObjectIDs.contains(obj.id) },
            set: { checked in
                if checked { selectedObjectIDs.insert(obj.id) } else { selectedObjectIDs.remove(obj.id) }
            }
        )
        return Toggle(isOn: isOn) {
            HStack(spacing: 6) {
                Image(systemName: iconName(for: obj.kind))
                    .foregroundStyle(iconColor(for: obj.kind))
                    .frame(width: 14)
                if let s = obj.schema, !s.isEmpty, schema.isEmpty && kind == .postgres {
                    Text(verbatim: "\(s).\(obj.name)").lineLimit(1)
                } else {
                    Text(verbatim: obj.name).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let est = obj.rowEstimate, est > 0 {
                    Text(verbatim: TreeNodeView.compact(est))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.callout)
        }
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .padding(.vertical, 1)
    }

    private var destinationSection: some View {
        HStack(spacing: 8) {
            Text(L("Save to")).font(.subheadline.weight(.medium))
            if let destinationURL {
                Text(verbatim: destinationURL.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(L("Will prompt for location ({0})", currentOptions.suggestedFilename(connectionName: request.session.config.displayName)))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(L("Choose…")) {
                if let url = saveBackupPanel(
                    suggestedFilename: currentOptions.suggestedFilename(connectionName: request.session.config.displayName),
                    allowedExtension: compress && format.supportsCompression ? "gz" : format.fileExtension
                ) {
                    destinationURL = url
                }
            }
            .controlSize(.small)
        }
    }

    // MARK: Running / Done / Failed

    private func runningBody(_ progress: BackupProgress) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(progress.phase).font(.subheadline.weight(.medium))
                Spacer()
                if let frac = progress.fraction {
                    Text(verbatim: "\(Int((frac * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let frac = progress.fraction {
                ProgressView(value: min(1, max(0, frac)))
            } else {
                ProgressView()
            }
            if !progress.currentObject.isEmpty {
                Text(verbatim: progress.currentObject)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(spacing: 16) {
                if progress.totalObjects > 0 {
                    statChip(L("Objects"), value: "\(progress.completedObjects) / \(progress.totalObjects)")
                }
                if progress.recordsProcessed > 0 {
                    statChip(L("Records"), value: "\(progress.recordsProcessed)")
                }
                if progress.bytesWritten > 0 {
                    statChip(L("Written"), value: formatByteCount(progress.bytesWritten))
                }
                Spacer()
            }
            .padding(.top, 4)
        }
        .padding(.vertical, 20)
    }

    private func doneBody(_ summary: BackupSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Backup complete")).font(.headline)
                    Text(verbatim: summary.fileURL.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }

            HStack(spacing: 16) {
                statChip(L("File Size"), value: formatByteCount(summary.bytesWritten))
                statChip(L("Objects"), value: "\(summary.objectsCount)")
                if summary.recordsCount > 0 {
                    statChip(L("Records"), value: "\(summary.recordsCount)")
                }
                statChip(L("Duration"), value: formatDuration(summary.duration))
                Spacer()
            }
            .padding(10)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))

            if !summary.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Warnings ({0})", summary.warnings.count))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(summary.warnings.indices, id: \.self) { i in
                                Text(verbatim: "• \(summary.warnings[i])")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 90)
                }
                .padding(8)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.vertical, 10)
    }

    private func failedBody(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "xmark.octagon.fill")
                    .font(.title)
                    .foregroundStyle(.red)
                Text(L("Backup failed")).font(.headline)
            }
            ScrollView {
                Text(verbatim: message)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            .padding(8)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
        }
        .padding(.vertical, 10)
    }

    private func statChip(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(verbatim: value).font(.callout.weight(.medium).monospacedDigit())
        }
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        HStack {
            switch phase {
            case .configure:
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Start Backup")) { startBackup() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canStart)

            case .running:
                Spacer()
                Button(L("Cancel"), role: .cancel) {
                    runningTask?.cancel()
                }

            case .done(let summary):
                Button(L("Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([summary.fileURL])
                }
                Spacer()
                Button(L("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)

            case .failed:
                Button(L("Back")) { phase = .configure }
                Spacer()
                Button(L("Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    // MARK: Actions

    private func loadSchemasAndObjects(applyPreselection: Bool) async {
        if kind == .postgres {
            let schemas = (try? await request.session.driver.schemas(in: database)) ?? []
            availableSchemas = schemas.filter { $0 != "pg_catalog" && $0 != "information_schema" }
        }
        await loadObjectsOnly(applyPreselection: applyPreselection)
    }

    private func loadObjectsOnly(applyPreselection: Bool) async {
        loadingObjects = true
        loadError = nil
        do {
            let list = try await BackupService.listBackupObjects(
                driver: request.session.driver,
                database: database,
                schema: (kind == .postgres && !schema.isEmpty) ? schema : nil
            )
            objects = list
            if applyPreselection, let pre = request.preselectedObject {
                if let match = list.first(where: { $0.id == pre.id || ($0.name == pre.name && $0.schema == pre.schema) }) {
                    selectedObjectIDs = [match.id]
                } else {
                    selectedObjectIDs = Set(list.map(\.id))
                }
            } else {
                selectedObjectIDs = Set(list.map(\.id))
            }
        } catch {
            loadError = error.localizedDescription
            objects = []
            selectedObjectIDs = []
        }
        loadingObjects = false
    }

    private func updateDestinationExtension() {
        guard let url = destinationURL else { return }
        var base = url
        if base.pathExtension.lowercased() == "gz" {
            base = base.deletingPathExtension()
        }
        base = base.deletingPathExtension().appendingPathExtension(format.fileExtension)
        if compress && format.supportsCompression {
            base = base.appendingPathExtension("gz")
        }
        destinationURL = base
    }

    private func startBackup() {
        let options = currentOptions
        let url: URL
        if let existing = destinationURL {
            url = existing
        } else {
            guard let picked = saveBackupPanel(
                suggestedFilename: options.suggestedFilename(connectionName: request.session.config.displayName),
                allowedExtension: (options.compress && options.format.supportsCompression) ? "gz" : options.format.fileExtension
            ) else { return }
            destinationURL = picked
            url = picked
        }

        phase = .running(BackupProgress(phase: L("Starting backup…")))
        let driver = request.session.driver

        runningTask = Task {
            do {
                let summary = try await BackupService.backup(driver: driver, options: options, to: url) { prog in
                    Task { @MainActor in
                        if case .running = self.phase {
                            self.phase = .running(prog)
                        }
                    }
                }
                phase = .done(summary)
            } catch is CancellationError {
                phase = .configure
            } catch {
                phase = .failed(error.localizedDescription)
            }
            runningTask = nil
        }
    }

    private func iconName(for kind: DBObjectKind) -> String {
        switch kind {
        case .table: return "tablecells"
        case .view: return "eye"
        case .materializedView: return "eye.fill"
        case .collection: return "doc.on.doc"
        case .systemCollection: return "gearshape"
        case .index: return "magnifyingglass.circle"
        case .key: return "key.horizontal"
        }
    }

    private func iconColor(for kind: DBObjectKind) -> Color {
        switch kind {
        case .table: return .blue
        case .view, .materializedView: return .purple
        case .collection: return .green
        case .systemCollection: return .gray
        case .index: return .indigo
        case .key: return .orange
        }
    }
}

// MARK: - Restore Sheet

struct RestoreSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: RestoreRequest

    private enum Phase {
        case configure
        case running(BackupProgress)
        case done(RestoreSummary)
        case failed(String)
    }

    @State private var phase: Phase = .configure
    @State private var sourceURL: URL?
    @State private var fileSize: Int64 = 0
    @State private var detected: DetectedBackupFile?
    @State private var database: String
    @State private var schema: String
    @State private var availableSchemas: [String] = []
    @State private var stopOnError = true
    @State private var dropExisting = false
    @State private var runningTask: Task<Void, Never>?

    init(request: RestoreRequest) {
        self.request = request
        _database = State(initialValue: request.initialDatabase)
        _schema = State(initialValue: request.initialSchema ?? "")
    }

    private var kind: DatabaseKind { request.session.kind }
    private var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    private var isSQLiteBinarySelected: Bool {
        if case .sqliteBinary = detected { return true }
        return false
    }

    private var databaseChoices: [String] {
        let names = request.session.databaseNames
        if database.isEmpty || names.contains(database) { return names }
        return [database] + names
    }

    private var schemaChoices: [String] {
        if schema.isEmpty || availableSchemas.contains(schema) { return availableSchemas }
        return [schema] + availableSchemas
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            switch phase {
            case .configure:
                configureBody
            case .running(let progress):
                runningBody(progress)
            case .done(let summary):
                doneBody(summary)
            case .failed(let message):
                failedBody(message)
            }
            Divider()
            footer
        }
        .padding(18)
        .frame(width: 520)
        .interactiveDismissDisabled(isRunning)
        .task {
            await loadSchemas()
        }
        .onChange(of: database) { _, _ in
            schema = ""
            Task { await loadSchemas() }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            DatabaseIcon(kind: kind, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Restore from Backup")).font(.headline)
                Text(verbatim: "\(request.session.config.displayName) · \(kind.displayName)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var configureBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            // File picker card
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("Backup File")).font(.subheadline.weight(.medium))
                    Spacer()
                    Button(L("Choose File…")) { pickFile() }
                        .controlSize(.small)
                }
                if let sourceURL {
                    HStack(spacing: 8) {
                        Image(systemName: "doc.zipper").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: sourceURL.lastPathComponent).font(.callout.weight(.medium)).lineLimit(1)
                                if let detected {
                                    Text(detected.displayName)
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(.quaternary, in: Capsule())
                                }
                                Spacer(minLength: 4)
                                Text(verbatim: formatByteCount(fileSize))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(verbatim: sourceURL.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                } else {
                    Text(L("Select a backup file to restore ({0}).", BackupService.allowedRestoreExtensions(for: kind).map { ".\($0)" }.joined(separator: ", ")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))

            Form {
                if !databaseChoices.isEmpty && kind != .elasticsearch {
                    Picker(L("Target Database"), selection: $database) {
                        ForEach(databaseChoices, id: \.self) { db in
                            Text(verbatim: db).tag(db)
                        }
                    }
                }
                if kind == .postgres {
                    Picker(L("Default Schema"), selection: $schema) {
                        Text(L("Default (from file)")).tag("")
                        ForEach(schemaChoices, id: \.self) { s in
                            Text(verbatim: s).tag(s)
                        }
                    }
                }
            }
            .formStyle(.columns)

            if !isSQLiteBinarySelected {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(L("Stop on first error"), isOn: $stopOnError)
                    if kind == .mongodb || kind == .elasticsearch || kind == .redis {
                        Toggle(
                            kind == .redis ? L("Flush target database before restore") : L("Drop existing objects before restore"),
                            isOn: $dropExisting
                        )
                    }
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
            }

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(
                    isSQLiteBinarySelected
                        ? L("Restoring a SQLite binary snapshot replaces the entire contents of the current database.")
                        : L("Restoring executes statements against the target database and may overwrite or duplicate existing data.")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func runningBody(_ progress: BackupProgress) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(progress.phase).font(.subheadline.weight(.medium))
                Spacer()
                if let frac = progress.fraction {
                    Text(verbatim: "\(Int((frac * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let frac = progress.fraction {
                ProgressView(value: min(1, max(0, frac)))
            } else {
                ProgressView()
            }
            if !progress.currentObject.isEmpty {
                Text(verbatim: progress.currentObject)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(spacing: 16) {
                if progress.recordsProcessed > 0 {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Processed")).font(.caption2).foregroundStyle(.secondary)
                        Text(verbatim: "\(progress.recordsProcessed)").font(.callout.weight(.medium).monospacedDigit())
                    }
                }
                Spacer()
            }
        }
        .padding(.vertical, 20)
    }

    private func doneBody(_ summary: RestoreSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: summary.errors.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.title)
                    .foregroundStyle(summary.errors.isEmpty ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.errors.isEmpty ? L("Restore complete") : L("Restore completed with errors"))
                        .font(.headline)
                    Text(verbatim: summary.fileURL.lastPathComponent)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Statements")).font(.caption2).foregroundStyle(.secondary)
                    Text(verbatim: "\(summary.statementsExecuted)").font(.callout.weight(.medium).monospacedDigit())
                }
                if summary.objectsRestored > 0 {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Objects")).font(.caption2).foregroundStyle(.secondary)
                        Text(verbatim: "\(summary.objectsRestored)").font(.callout.weight(.medium).monospacedDigit())
                    }
                }
                if summary.recordsRestored > 0 {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Records")).font(.caption2).foregroundStyle(.secondary)
                        Text(verbatim: "\(summary.recordsRestored)").font(.callout.weight(.medium).monospacedDigit())
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Duration")).font(.caption2).foregroundStyle(.secondary)
                    Text(verbatim: formatDuration(summary.duration)).font(.callout.weight(.medium).monospacedDigit())
                }
                Spacer()
            }
            .padding(10)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))

            if !summary.errors.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Errors ({0})", summary.errors.count))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.red)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(summary.errors.indices, id: \.self) { i in
                                Text(verbatim: "• \(summary.errors[i])")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                }
                .padding(8)
                .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.vertical, 10)
    }

    private func failedBody(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "xmark.octagon.fill")
                    .font(.title)
                    .foregroundStyle(.red)
                Text(L("Restore failed")).font(.headline)
            }
            ScrollView {
                Text(verbatim: message)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            .padding(8)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var footer: some View {
        HStack {
            switch phase {
            case .configure:
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Restore")) { startRestore() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(sourceURL == nil || request.session.config.readOnly)

            case .running:
                Spacer()
                Button(L("Cancel"), role: .cancel) {
                    runningTask?.cancel()
                }

            case .done:
                Spacer()
                Button(L("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)

            case .failed:
                Button(L("Back")) { phase = .configure }
                Spacer()
                Button(L("Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func loadSchemas() async {
        guard kind == .postgres else { return }
        let schemas = (try? await request.session.driver.schemas(in: database)) ?? []
        availableSchemas = schemas.filter { $0 != "pg_catalog" && $0 != "information_schema" }
    }

    private func pickFile() {
        guard let url = Panels.open(extensions: BackupService.allowedRestoreExtensions(for: kind)) else { return }
        sourceURL = url
        fileSize = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        detected = BackupService.detectBackupFile(url: url, kind: kind)
    }

    private func startRestore() {
        guard let url = sourceURL else { return }
        let options = RestoreOptions(
            database: database,
            schema: (kind == .postgres && !schema.isEmpty) ? schema : nil,
            stopOnError: stopOnError,
            dropExisting: dropExisting
        )
        phase = .running(BackupProgress(phase: L("Starting restore…")))
        let driver = request.session.driver
        let session = request.session

        runningTask = Task {
            do {
                let summary = try await BackupService.restore(driver: driver, from: url, options: options) { prog in
                    Task { @MainActor in
                        if case .running = self.phase {
                            self.phase = .running(prog)
                        }
                    }
                }
                await session.reloadDatabases()
                phase = .done(summary)
            } catch is CancellationError {
                phase = .configure
            } catch {
                phase = .failed(error.localizedDescription)
            }
            runningTask = nil
        }
    }
}
