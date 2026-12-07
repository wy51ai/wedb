import AppKit
import SwiftUI
import WeDBCore

struct SettingsView: View {
    @AppStorage("pageSize") private var pageSize = 200
    @AppStorage("maxResultRows") private var maxResultRows = 5000
    @AppStorage("confirmDangerous") private var confirmDangerous = true
    @AppStorage("editorFontSize") private var editorFontSize = 13.0
    @Bindable private var localizer = Localizer.shared
    @State private var launchLanguage = Localizer.shared.preference

    var body: some View {
        Form {
            Section(L("General")) {
                Picker(L("Language"), selection: $localizer.preference) {
                    ForEach(AppLanguage.allCases) { Text($0.displayName).tag($0) }
                }
                if localizer.preference != launchLanguage {
                    HStack {
                        Text(L("Some system menu items update after WeDB relaunches."))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(L("Relaunch Now")) { AppRelauncher.relaunch() }
                            .controlSize(.small)
                    }
                }
            }
            Section(L("Data")) {
                Picker(L("Rows per page"), selection: $pageSize) {
                    ForEach([50, 100, 200, 500, 1000, 5000], id: \.self) { Text(verbatim: "\($0)").tag($0) }
                }
                Picker(L("Max rows per query result"), selection: $maxResultRows) {
                    ForEach([1000, 5000, 10000, 50000, 100000], id: \.self) { Text(verbatim: "\($0)").tag($0) }
                }
            }
            Section(L("Editor")) {
                Stepper(L("Font size: {0}", Int(editorFontSize)), value: $editorFontSize, in: 9...24)
            }
            Section(L("Safety")) {
                Toggle(L("Ask before drop / truncate / kill"), isOn: $confirmDangerous)
            }
            Section(L("Storage")) {
                LabeledContent(L("Saved data"), value: AppPaths.supportDirectory.path)
                Text(L("Passwords are stored in the macOS Keychain.")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .padding(.vertical, 8)
    }
}

enum AppRelauncher {
    static func relaunch() {
        let url = Bundle.main.bundleURL
        guard url.pathExtension == "app" else { NSApp.terminate(nil); return }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
