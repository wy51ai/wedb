import AppKit
import Foundation
import UniformTypeIdentifiers
import WeDBCore

extension AppModel {
    var selectedConfig: ConnectionConfig? {
        guard let id = selectedConnectionID else { return nil }
        return store.connections.first { $0.id == id }
    }

    func closeSelectedTab() {
        if let s = selectedSession, let tab = s.selectedTabID {
            s.closeTab(tab)
        } else {
            NSApp.keyWindow?.performClose(nil)
        }
    }

    func selectAdjacentTab(_ delta: Int) {
        guard let s = selectedSession, !s.tabs.isEmpty else { return }
        let idx = s.tabs.firstIndex { $0.id == s.selectedTabID } ?? 0
        let next = (idx + delta + s.tabs.count) % s.tabs.count
        s.selectedTabID = s.tabs[next].id
    }

    func runInSelectedQuery(all: Bool) {
        guard let tab = selectedSession?.selectedTab else { return }
        if case .query(let q) = tab.content {
            all ? q.runAll() : q.runCurrent()
        }
    }

    func cancelSelectedQuery() {
        guard let tab = selectedSession?.selectedTab else { return }
        if case .query(let q) = tab.content { q.cancel() }
    }

    func refreshSelected() {
        guard let s = selectedSession else { return }
        if let tab = s.selectedTab {
            switch tab.content {
            case .table(let m): m.reload()
            case .processes(let m): m.load()
            case .query: Task { await s.reloadDatabases() }
            }
        } else {
            Task { await s.reloadDatabases() }
        }
    }

    func saveSelectedTab(saveAs: Bool) {
        guard let tab = selectedSession?.selectedTab else { return }
        switch tab.content {
        case .table(let m):
            m.commit()
        case .query(let q):
            if let url = q.fileURL, !saveAs {
                write(q, to: url)
            } else {
                let ext: String
                switch q.session?.kind {
                case .mongodb: ext = "js"
                case .redis: ext = "redis"
                case .elasticsearch: ext = "http"
                default: ext = "sql"
                }
                Panels.save(name: q.title, ext: ext) { [weak self] url in self?.write(q, to: url) }
            }
        case .processes:
            break
        }
    }

    private func write(_ q: QueryTabModel, to url: URL) {
        do {
            try q.text.write(to: url, atomically: true, encoding: .utf8)
            q.markSaved(url: url)
        } catch {
            show(error: error, title: L("Could not save file"))
        }
    }

    func openFile() {
        guard let s = selectedSession, s.isConnected, let url = Panels.open(extensions: ["sql", "js", "redis", "http", "json", "txt"]) else { return }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let q = s.openQuery(text: text)
            q.markSaved(url: url)
        } catch {
            show(error: error, title: L("Could not open file"))
        }
    }

    func importConnections() {
        guard let url = Panels.open(extensions: ["json"]) else { return }
        do {
            let n = try store.importJSON(Data(contentsOf: url))
            alert = AppAlert(title: L("Import complete"), message: L("Imported {0} connection(s).", n))
        } catch {
            show(error: error, title: L("Import failed"))
        }
    }

    func exportConnections() {
        let a = NSAlert()
        a.messageText = L("Export connections")
        a.informativeText = L("Include saved passwords in the exported file? The file will contain them in plain text.")
        a.addButton(withTitle: L("Without Passwords"))
        a.addButton(withTitle: L("Include Passwords"))
        a.addButton(withTitle: L("Cancel"))
        let resp = a.runModal()
        if resp == .alertThirdButtonReturn { return }
        let include = resp == .alertSecondButtonReturn
        Panels.save(name: "WeDB Connections", ext: "json") { [weak self] url in
            guard let self else { return }
            do {
                try self.store.exportJSON(includePasswords: include).write(to: url, options: .atomic)
            } catch {
                self.show(error: error, title: L("Export failed"))
            }
        }
    }

    func duplicate(_ config: ConnectionConfig) {
        let copy = store.duplicate(config)
        selectedConnectionID = copy.id
    }

    func copyURL(_ config: ConnectionConfig) {
        Panels.copy(ConnectionURLParser.url(for: store.withPassword(config), includePassword: false))
    }
}
