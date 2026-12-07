import AppKit
import SwiftUI
import WeDBCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (e.g. `swift run`) rather than from the .app bundle.
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct WeDBApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var app = AppModel()

    init() {
        UserDefaults.standard.register(defaults: [
            "pageSize": 200,
            "maxResultRows": 5000,
            "confirmDangerous": true,
            "editorFontSize": 13.0,
        ])
    }

    var body: some Scene {
        Window("WeDB", id: "main") {
            MainView()
                .environment(app)
                .frame(minWidth: 900, minHeight: 560)
        }
        .defaultSize(width: 1320, height: 820)
        .commands { AppCommands(app: app) }

        Settings {
            SettingsView()
        }
    }
}

struct AppCommands: Commands {
    let app: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(L("New Connection…")) { app.newConnection() }
                .keyboardShortcut("n", modifiers: .command)
            Button(L("New Query Tab")) { app.selectedSession?.openQuery() }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(app.selectedSession?.isConnected != true)
            Divider()
            Button(L("Open SQL File…")) { app.openFile() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(app.selectedSession?.isConnected != true)
        }
        CommandGroup(replacing: .saveItem) {
            Button(L("Close Tab")) { app.closeSelectedTab() }
                .keyboardShortcut("w", modifiers: .command)
            Button(L("Save")) { app.saveSelectedTab(saveAs: false) }
                .keyboardShortcut("s", modifiers: .command)
            Button(L("Save As…")) { app.saveSelectedTab(saveAs: true) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
        }
        CommandGroup(after: .importExport) {
            Button(L("Import Connections…")) { app.importConnections() }
            Button(L("Export Connections…")) { app.exportConnections() }
        }
        TextEditingCommands()
        CommandMenu(L("Database")) {
            Button(L("Run Statement")) { app.runInSelectedQuery(all: false) }
                .keyboardShortcut(.return, modifiers: .command)
            Button(L("Run All")) { app.runInSelectedQuery(all: true) }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
            Button(L("Cancel Query")) { app.cancelSelectedQuery() }
                .keyboardShortcut(".", modifiers: .command)
            Divider()
            Button(L("Refresh")) { app.refreshSelected() }
                .keyboardShortcut("r", modifiers: .command)
            Button(L("Server Activity")) { app.selectedSession?.openProcesses() }
                .disabled(app.selectedSession?.isConnected != true)
            Divider()
            Button(L("Backup Database…")) { app.selectedSession?.openBackup() }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(app.selectedSession?.isConnected != true)
            Button(L("Restore from Backup…")) { app.selectedSession?.openRestore() }
                .disabled(app.selectedSession?.isConnected != true || app.selectedSession?.config.readOnly == true)
            Divider()
            Button(L("Connect")) { if let c = app.selectedConfig { app.open(c) } }
                .disabled(app.selectedConfig == nil)
            Button(L("Disconnect")) { if let id = app.selectedConnectionID { app.disconnect(id) } }
                .disabled(app.selectedSession?.isConnected != true)
            Button(L("Edit Connection…")) { if let c = app.selectedConfig { app.edit(c) } }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(app.selectedConfig == nil)
        }
        CommandGroup(after: .sidebar) {
            Button(app.showHistory ? L("Hide Query History") : L("Show Query History")) { app.showHistory.toggle() }
                .keyboardShortcut("y", modifiers: [.command, .shift])
            Picker(L("Language"), selection: Binding(
                get: { Localizer.shared.preference },
                set: { Localizer.shared.preference = $0 }
            )) {
                ForEach(AppLanguage.allCases) { Text($0.displayName).tag($0) }
            }
            Divider()
            Button(L("Next Tab")) { app.selectAdjacentTab(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button(L("Previous Tab")) { app.selectAdjacentTab(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
        }
    }
}
