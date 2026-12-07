import Foundation
import Observation
import Security
import WeDBCore

enum Keychain {
    static let service = "dev.wyai.wedb.connections"

    static func password(for id: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func setPassword(_ password: String, for id: UUID) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
        let data = Data(password.utf8)
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "WeDB connection password"
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func deletePassword(for id: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum AppPaths {
    static var supportDirectory: URL {
        let dir: URL
        if let override = ProcessInfo.processInfo.environment["WEDB_SUPPORT_DIR"], !override.isEmpty {
            dir = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            dir = base.appendingPathComponent("WeDB", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    static func writePrivate(_ data: Data, to url: URL) {
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {}
    }
}

@MainActor
@Observable
final class ConnectionStore {
    private(set) var connections: [ConnectionConfig] = []
    var loadError: String?

    private let fileURL: URL

    init(fileURL: URL = AppPaths.supportDirectory.appendingPathComponent("connections.json")) {
        self.fileURL = fileURL
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            connections = try decoder.decode([ConnectionConfig].self, from: data)
        } catch {
            loadError = L("Could not read saved connections: {0}", error.localizedDescription)
        }
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(connections) {
            AppPaths.writePrivate(data, to: fileURL)
        }
    }

    /// Returns the config with its password filled from the Keychain.
    func withPassword(_ config: ConnectionConfig) -> ConnectionConfig {
        var c = config
        if c.savePassword, c.password.isEmpty, let pw = Keychain.password(for: c.id) { c.password = pw }
        return c
    }

    func save(_ config: ConnectionConfig) {
        let normalized = ConnectionURLParser.sanitizingURICredentials(config)
        var stored = normalized
        if normalized.savePassword {
            Keychain.setPassword(normalized.password, for: normalized.id)
        } else {
            Keychain.deletePassword(for: normalized.id)
        }
        stored.password = ""
        if let idx = connections.firstIndex(where: { $0.id == normalized.id }) {
            connections[idx] = stored
        } else {
            connections.append(stored)
        }
        persist()
    }

    func delete(_ id: UUID) {
        connections.removeAll { $0.id == id }
        Keychain.deletePassword(for: id)
        persist()
    }

    func duplicate(_ config: ConnectionConfig) -> ConnectionConfig {
        var copy = withPassword(config)
        copy.id = UUID()
        copy.name = L("{0} copy", config.displayName)
        copy.createdAt = Date()
        save(copy)
        return copy
    }

    func move(from source: IndexSet, to destination: Int, inGroup group: String) {
        var groupItems = connections.filter { $0.group == group }
        groupItems.move(fromOffsets: source, toOffset: destination)
        let others = connections.filter { $0.group != group }
        connections = others + groupItems
        persist()
    }

    var groups: [String] {
        var seen: [String] = []
        for c in connections where !seen.contains(c.group) { seen.append(c.group) }
        return seen.sorted { a, b in a.isEmpty ? false : (b.isEmpty ? true : a.localizedStandardCompare(b) == .orderedAscending) }
    }

    func exportJSON(includePasswords: Bool) throws -> Data {
        let list = connections.map { c -> ExportedConnection in
            let full = ConnectionURLParser.sanitizingURICredentials(withPassword(c))
            var clean = full
            clean.password = ""
            return ExportedConnection(config: clean, password: includePasswords ? full.password : nil)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(list)
    }

    func importJSON(_ data: Data) throws -> Int {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let list = try decoder.decode([ExportedConnection].self, from: data)
        for item in list {
            var c = item.config
            if connections.contains(where: { $0.id == c.id }) { c.id = UUID() }
            c.password = item.password ?? ""
            save(c)
        }
        return list.count
    }
}

struct ExportedConnection: Codable {
    var config: ConnectionConfig
    var password: String?
}

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var connectionID: UUID
    var connectionName: String
    var database: String
    var text: String
    var date: Date
    var duration: TimeInterval
    var succeeded: Bool
    var summary: String
}

@MainActor
@Observable
final class QueryHistory {
    private(set) var entries: [HistoryEntry] = []
    private let fileURL = AppPaths.supportDirectory.appendingPathComponent("history.json")
    private let limit = 1000

    init() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: fileURL), let list = try? decoder.decode([HistoryEntry].self, from: data) {
            entries = list
        }
    }

    func add(_ entry: HistoryEntry) {
        if let first = entries.first, first.text == entry.text, first.connectionID == entry.connectionID {
            entries[0] = entry
        } else {
            entries.insert(entry, at: 0)
        }
        if entries.count > limit { entries.removeLast(entries.count - limit) }
        persist()
    }

    func remove(_ ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
        persist()
    }

    func clear() {
        entries.removeAll()
        persist()
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(entries) { AppPaths.writePrivate(data, to: fileURL) }
    }
}
