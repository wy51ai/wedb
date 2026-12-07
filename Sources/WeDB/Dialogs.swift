import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WeDBCore

struct PasswordPromptView: View {
    @Environment(AppModel.self) private var app
    let config: ConnectionConfig
    @State private var password = ""
    @State private var remember = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                DatabaseIcon(kind: config.kind, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Password for “{0}”", config.displayName)).font(.headline)
                    Text(verbatim: "\(config.username)@\(config.host):\(String(config.port))").font(.callout).foregroundStyle(.secondary)
                }
            }
            SecureField(L("Password"), text: $password)
                .textFieldStyle(.roundedBorder)
                .onSubmit(connect)
            Toggle(L("Remember in Keychain"), isOn: $remember)
            HStack {
                Spacer()
                Button(L("Cancel"), role: .cancel) { app.passwordPrompt = nil }
                    .keyboardShortcut(.cancelAction)
                Button(L("Connect"), action: connect)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func connect() {
        if remember {
            var c = config
            c.password = password
            c.savePassword = true
            app.store.save(c)
        }
        app.passwordPrompt = nil
        app.connect(config, password: password)
    }
}

struct TextPromptView: View {
    @Environment(AppModel.self) private var app
    let request: TextPromptRequest
    @State private var values: [String]

    init(request: TextPromptRequest) {
        self.request = request
        let initial = (0..<request.fields.count).map { i in
            i < request.initialValues.count ? request.initialValues[i] : ""
        }
        _values = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title).font(.headline)
            if !request.message.isEmpty {
                Text(request.message).font(.callout).foregroundStyle(.secondary)
            }
            ForEach(request.fields.indices, id: \.self) { i in
                TextField(request.fields[i], text: $values[i])
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)
            }
            HStack {
                Spacer()
                Button(L("Cancel"), role: .cancel) { app.textPrompt = nil }
                    .keyboardShortcut(.cancelAction)
                Button(request.actionTitle, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(values.first?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func submit() {
        guard !(values.first?.trimmingCharacters(in: .whitespaces).isEmpty ?? true) else { return }
        app.textPrompt = nil
        request.action(values)
    }
}

/// Full value viewer / editor for a single cell.
struct ValueViewerRequest: Identifiable {
    let id = UUID()
    var title: String
    var value: String?
    var typeName: String
    var editable: Bool
    var onSave: (String?) -> Void = { _ in }
}

struct ValueViewerView: View {
    @Environment(\.dismiss) private var dismiss
    let request: ValueViewerRequest
    @State private var text: String
    @State private var isNull: Bool
    @State private var wrap = true

    init(request: ValueViewerRequest) {
        self.request = request
        _text = State(initialValue: request.value ?? "")
        _isNull = State(initialValue: request.value == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(request.title).font(.headline)
                if !request.typeName.isEmpty {
                    Text(request.typeName).font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
                Spacer()
                Text(L("{0} characters", text.count)).font(.caption).foregroundStyle(.secondary)
            }
            CodeEditor(text: $text, language: looksLikeJSON ? .json : .plain, isEditable: request.editable && !isNull, wrapLines: wrap)
                .opacity(isNull ? 0.4 : 1)
                .overlay {
                    if isNull { Text(verbatim: "NULL").font(.title2.monospaced()).foregroundStyle(.secondary) }
                }
                .border(Color(nsColor: .separatorColor))
            HStack {
                if request.editable {
                    Toggle(L("NULL"), isOn: $isNull)
                }
                Toggle(L("Wrap"), isOn: $wrap)
                if looksLikeJSON {
                    Button(L("Format JSON")) { if let f = Self.prettyJSON(text) { text = f } }
                    Button(L("Minify")) { if let f = Self.prettyJSON(text, pretty: false) { text = f } }
                }
                Button(L("Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Spacer()
                if request.editable {
                    Button(L("Cancel"), role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button(L("Apply")) {
                        request.onSave(isNull ? nil : text)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(L("Close")) { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 360, idealHeight: 480)
    }

    private var looksLikeJSON: Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t.hasPrefix("{") && t.hasSuffix("}")) || (t.hasPrefix("[") && t.hasSuffix("]"))
    }

    static func prettyJSON(_ text: String, pretty: Bool = true) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) else { return nil }
        var opts: JSONSerialization.WritingOptions = [.withoutEscapingSlashes, .sortedKeys]
        if pretty { opts.insert(.prettyPrinted) }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: opts) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Editor for a whole MongoDB or Elasticsearch document (insert or replace).
struct DocumentEditorRequest: Identifiable {
    let id = UUID()
    var title: String
    var original: String?
    var text: String
    var isJSON: Bool = false
}

struct DocumentEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let request: DocumentEditorRequest
    let save: (String?, String) async throws -> Void
    @State private var text: String
    @State private var error: String?
    @State private var saving = false

    init(request: DocumentEditorRequest, save: @escaping (String?, String) async throws -> Void) {
        self.request = request
        self.save = save
        _text = State(initialValue: request.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.title).font(.headline)
            Text(request.isJSON
                 ? L("Enter a valid JSON document object (optional _id field sets the document ID).")
                 : L("Shell syntax is accepted: ObjectId(\"…\"), ISODate(\"…\"), NumberLong(…), NumberDecimal(\"…\"), unquoted keys, comments."))
                .font(.caption).foregroundStyle(.secondary)
            CodeEditor(text: $text, language: request.isJSON ? .json : .mongo)
                .border(Color(nsColor: .separatorColor))
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled).lineLimit(4)
            }
            HStack {
                Button(L("Validate")) {
                    do {
                        if request.isJSON {
                            guard (try JSONSerialization.jsonObject(with: Data(text.utf8))) is [String: Any] else {
                                throw DatabaseError(L("Expected a JSON object"))
                            }
                        } else {
                            _ = try ShellParser.parseDocument(text)
                        }
                        error = nil
                    } catch let e { error = e.localizedDescription }
                }
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(request.original == nil ? L("Insert") : L("Save")) {
                    saving = true
                    Task {
                        do {
                            try await save(request.original, text)
                            dismiss()
                        } catch let e {
                            error = e.localizedDescription
                        }
                        saving = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving)
            }
        }
        .padding(16)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 420, idealHeight: 560)
    }
}

struct SQLPreviewView: View {
    @Environment(\.dismiss) private var dismiss
    let statements: [String]
    @State private var text: String

    init(statements: [String]) {
        self.statements = statements
        _text = State(initialValue: statements.joined(separator: "\n"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Pending changes ({0} statements, run in one transaction)", statements.count)).font(.headline)
            CodeEditor(text: $text, language: .sql(.postgres), isEditable: false)
                .border(Color(nsColor: .separatorColor))
            HStack {
                Button(L("Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Spacer()
                Button(L("Close")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 320)
    }
}

struct DatabaseIcon: View {
    let kind: DatabaseKind
    var size: CGFloat = 18

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(color.gradient)
            Text(letters)
                .font(.system(size: size * 0.42, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }

    private var letters: String {
        switch kind {
        case .postgres: return "Pg"
        case .mysql: return "My"
        case .mariadb: return "Ma"
        case .sqlite: return "Sq"
        case .clickhouse: return "CH"
        case .mongodb: return "Mg"
        case .redis: return "Rd"
        case .elasticsearch: return "ES"
        }
    }

    private var color: Color {
        switch kind {
        case .postgres: return Color(red: 0.20, green: 0.40, blue: 0.67)
        case .mysql: return Color(red: 0.00, green: 0.46, blue: 0.56)
        case .mariadb: return Color(red: 0.12, green: 0.31, blue: 0.43)
        case .sqlite: return Color(red: 0.18, green: 0.53, blue: 0.78)
        case .clickhouse: return Color(red: 0.84, green: 0.60, blue: 0.04)
        case .mongodb: return Color(red: 0.20, green: 0.60, blue: 0.30)
        case .redis: return Color(red: 0.78, green: 0.16, blue: 0.16)
        case .elasticsearch: return Color(red: 0.36, green: 0.30, blue: 0.70)
        }
    }
}

enum ConnectionColor: String, CaseIterable, Identifiable {
    case none, red, orange, yellow, green, blue, purple, gray
    var id: String { rawValue }

    var color: Color? {
        switch self {
        case .none: return nil
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .blue: return .blue
        case .purple: return .purple
        case .gray: return .gray
        }
    }

    var label: String {
        switch self {
        case .none: return L("None")
        case .red: return L("Red")
        case .orange: return L("Orange")
        case .yellow: return L("Yellow")
        case .green: return L("Green")
        case .blue: return L("Blue")
        case .purple: return L("Purple")
        case .gray: return L("Gray")
        }
    }
}

extension ConnectionConfig {
    var tagColor: Color? { ConnectionColor(rawValue: colorTag)?.color }
}

@MainActor
enum Panels {
    static func save(name: String, ext: String, completion: @escaping (URL) -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name.hasSuffix("." + ext) ? name : name + "." + ext
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if panel.runModal() == .OK, let url = panel.url { completion(url) }
    }

    static func open(extensions: [String]) -> URL? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
