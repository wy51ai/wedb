#if DEBUG
import AppKit
import SwiftUI
import WeDBCore

/// Debug-only scripted walkthrough. Enabled by setting WEDB_AUTOTEST to an output directory;
/// drives the real models, renders every window to PNG and writes a PASS/FAIL log.
extension NSView {
    func firstSubview<T: NSView>(of type: T.Type) -> T? {
        for v in subviews { if let t = v as? T ?? v.firstSubview(of: type) { return t } }
        return nil
    }
}

@MainActor
enum AutoTest {
    static var started = false
    static var dir: URL!
    static var log: [String] = []
    static var failures = 0

    static func startIfRequested(_ app: AppModel) {
        guard !started, let path = ProcessInfo.processInfo.environment["WEDB_AUTOTEST"], !path.isEmpty else { return }
        started = true
        dir = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let savedLanguage = Localizer.shared.preference
        Localizer.shared.preference = ProcessInfo.processInfo.environment["WEDB_AUTOTEST_LANG"].flatMap(AppLanguage.init(rawValue:)) ?? .english
        Task {
            await run(app)
            note("DONE failures=\(failures)")
            flush()
            Localizer.shared.preference = savedLanguage
            NSApp.terminate(nil)
        }
    }

    static func note(_ s: String) {
        log.append(s)
        print(s)
        flush()
    }

    static func flush() {
        try? log.joined(separator: "\n").write(to: dir.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8)
    }

    static func check(_ ok: Bool, _ what: String) {
        if !ok { failures += 1 }
        note((ok ? "PASS " : "FAIL ") + what)
    }

    static func wait(_ timeout: Double = 20, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return cond()
    }

    static func pause(_ s: Double = 0.8) async {
        try? await Task.sleep(for: .milliseconds(Int(s * 1000)))
    }

    static func snap(_ name: String) async {
        await pause()
        var i = 0
        for w in NSApp.windows where w.isVisible && w.frame.width > 50 {
            guard let view = w.contentView?.superview ?? w.contentView else { continue }
            if let cg = windowImage(w) ?? cachedImage(view) {
                let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
                try? data?.write(to: dir.appendingPathComponent(i == 0 ? "\(name).png" : "\(name)-\(i).png"))
            }
            i += 1
        }
        note("snap \(name) (\(i) windows)")
    }

    static func standalone<V: View>(_ name: String, _ view: V, _ app: AppModel) async {
        let host = NSHostingView(rootView: view.environment(app))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.setContentSize(host.fittingSize.width > 0 ? NSSize(width: max(host.fittingSize.width, 360), height: max(host.fittingSize.height, 160)) : NSSize(width: 680, height: 480))
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        await pause()
        if let cg = windowImage(window) ?? cachedImage(host) {
            try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
        }
        window.orderOut(nil)
        note("snap \(name)")
    }

    typealias CaptureFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// Composited window contents as the WindowServer shows them (the API is hidden from the SDK but still exported).
    static func windowImage(_ w: NSWindow) -> CGImage? {
        guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        let fn = unsafeBitCast(sym, to: CaptureFn.self)
        // optionIncludingWindow = 1 << 3, boundsIgnoreFraming = 1 << 0
        return fn(.null, 1 << 3, UInt32(w.windowNumber), 1 << 0)?.takeRetainedValue()
    }

    static func cachedImage(_ view: NSView) -> CGImage? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.cgImage
    }

    static func config(_ kind: DatabaseKind, _ app: AppModel) -> ConnectionConfig? {
        app.store.connections.first { $0.kind == kind }
    }

    static func connect(_ kind: DatabaseKind, _ app: AppModel) async -> ConnectionSession? {
        guard let c = config(kind, app) else { check(false, "\(kind) config present"); return nil }
        app.connect(c, password: ProcessInfo.processInfo.environment["WEDB_TEST_PW_\(kind.rawValue.uppercased())"] ?? "")
        guard let s = app.sessions[c.id] else { return nil }
        let ok = await wait { s.isConnected && !s.databases.isEmpty }
        check(ok, "\(kind) connects (\(s.status))")
        return ok ? s : nil
    }

    static func openTable(_ s: ConnectionSession, _ ref: TableRef) async -> TableDataModel? {
        s.openTable(ref)
        guard let tab = s.selectedTab, case .table(let m) = tab.content else { return nil }
        let ok = await wait { !m.isLoading && m.result != nil && m.structure != nil }
        check(ok && m.error == nil, "open \(ref.displayName): \(m.baseRowCount) rows, \(m.columns.count) cols, error=\(m.error ?? "nil")")
        return m
    }

    static func runQuery(_ s: ConnectionSession, db: String?, schema: String? = nil, _ text: String) async -> QueryTabModel {
        let q: QueryTabModel
        if let tab = s.selectedTab, case .query(let existing) = tab.content {
            q = existing
            if let db { q.switchDatabase(db) }
            if let schema { q.schema = schema }
        } else {
            q = s.openQuery(database: db, schema: schema)
        }
        q.text = text
        q.runAll()
        _ = await wait(30) { !q.isRunning }
        note("query -> \(q.results.count) results, error=\(q.error ?? "nil")")
        return q
    }

    static func commitAndWait(_ m: TableDataModel) async -> Bool {
        m.commit()
        let ok = await wait { !m.isLoading && !m.hasChanges }
        if let e = m.commitError { note("commit error: \(e)") }
        _ = await wait { m.totalCount != nil && !m.isCounting }
        return ok && m.commitError == nil
    }

    static func col(_ m: TableDataModel, _ name: String) -> Int {
        m.columns.firstIndex { $0.name == name } ?? -1
    }

    static func run(_ app: AppModel) async {
        await pause(0.5)
        if let w = NSApp.windows.first(where: { $0.isVisible }) {
            w.level = .floating
            w.orderFrontRegardless()
        }
        await pause(1.0)
        let cols = ["id", "username", "password", "email", "phone"].map { ResultColumn(name: $0, typeName: "text") }
        let rows: [[String?]] = (1...5).map { i in ["00000000-0000-4000-8000-00000000000\(i)", "alice0\(i)", "$2b$10$examplehashvalue0000000000000000000000", i == 2 ? "user@example.com" : nil, i < 3 ? "555-010\(i)" : nil] }
        await standalone("00-grid", DataGridView(columns: cols, rowCount: rows.count, reloadToken: 0, selection: .constant([]), value: { rows[$0][$1] }).frame(width: 900, height: 260), app)
        if ProcessInfo.processInfo.environment["WEDB_AUTOTEST_GRID_ONLY"] != nil { return }
        check(app.store.connections.count >= 3, "seeded connections loaded (\(app.store.connections.count))")
        await snap("01-welcome")
        check(NSApp.windows.contains { $0.contentView?.superview?.firstSubview(of: LinelessSplitView.self) != nil }, "sidebar divider line hidden")

        app.newConnection(kind: .mysql)
        await snap("02-new-connection")
        app.editorRequest = nil
        await pause()

        // Parsing a URL like the editor does
        let parsed = ConnectionURLParser.parse("postgresql://u%40x:p%3Aw@db.example.com:6543/app?sslmode=require")
        check(parsed?.username == "u@x" && parsed?.password == "p:w" && parsed?.port == 6543 && parsed?.sslMode == .require, "URL import parse")

        await postgres(app)
        await mysql(app)
        await mongo(app)

        await standalone("50-value-viewer", ValueViewerView(request: ValueViewerRequest(title: "meta", value: "{\"k\": [1, 2], \"s\": \"v\"}", typeName: "jsonb", editable: true)), app)
        await standalone("51-document-editor", DocumentEditorView(request: DocumentEditorRequest(title: "Edit document", original: "{}", text: "{\n  _id: ObjectId(\"6b07cd519247f853b256de57\"),\n  name: \"Bob\",\n  created: ISODate(\"2024-01-02T03:04:05.678Z\")\n}")) { _, _ in }, app)
        await standalone("52-sql-preview", SQLPreviewView(statements: ["UPDATE \"shop\".\"users\" SET \"name\" = 'Bobby' WHERE \"id\" = 1;", "DELETE FROM \"shop\".\"users\" WHERE \"id\" = 4;"]), app)
        if let c = config(.postgres, app) { await standalone("53-password", PasswordPromptView(config: c), app) }
        await standalone("54-settings", SettingsView(), app)

        app.showHistory = true
        await snap("40-history")
        check(app.history.entries.count >= 5, "history recorded \(app.history.entries.count) entries")
        app.showHistory = false

        let before = Localizer.shared.preference
        Localizer.shared.preference = Localizer.shared.isChinese ? .english : .chinese
        await snap("60-language-switched")
        Localizer.shared.preference = before
    }

    static func postgres(_ app: AppModel) async {
        guard let s = await connect(.postgres, app) else { return }
        if let db = s.databases.first(where: { $0.title == "postgres" }) {
            _ = await wait { db.children != nil }
            if let shop = db.children?.first(where: { $0.title == "shop" }) {
                shop.isExpanded = true
                await s.loadChildren(shop)
                check(shop.children?.contains { $0.title == "users" } == true, "pg tree shows shop.users")
            } else { check(false, "pg schema shop present") }
        }
        await snap("10-pg-connected")

        guard let m = await openTable(s, TableRef(database: "postgres", schema: "shop", name: "users", kind: .table)) else { return }
        _ = await wait { m.totalCount != nil }
        check(m.columns.count == 20 && m.totalCount == 3, "pg users has 20 columns / 3 rows")
        check(m.canEdit, "pg users editable (\(m.readOnlyReason ?? "ok"))")
        await snap("11-pg-table")

        let nameCol = col(m, "name")
        let bobRow = (0..<m.baseRowCount).first { m.value(row: $0, column: nameCol) == "Bob" } ?? 1
        m.setValue("Bobby", row: bobRow, column: nameCol)
        m.addRow()
        m.setValue("Temp User", row: m.displayRowCount - 1, column: nameCol)
        let sql = m.pendingSQL()
        note("pending SQL: \(sql)")
        check(sql.count == 2 && sql[0].hasPrefix("UPDATE") && sql[1].hasPrefix("INSERT"), "pg pending SQL built")
        await snap("12-pg-pending-edits")
        check(await commitAndWait(m), "pg commit update+insert")
        check((0..<m.baseRowCount).contains { m.value(row: $0, column: nameCol) == "Bobby" } && m.totalCount == 4, "pg edits persisted (count \(m.totalCount ?? -1))")

        // Revert
        if let r = (0..<m.baseRowCount).first(where: { m.value(row: $0, column: nameCol) == "Bobby" }) { m.setValue("Bob", row: r, column: nameCol) }
        if let r = (0..<m.baseRowCount).first(where: { m.value(row: $0, column: nameCol) == "Temp User" }) { m.deleteRows(IndexSet(integer: r)) }
        check(await commitAndWait(m), "pg commit revert+delete")
        check(m.totalCount == 3, "pg back to 3 rows")

        m.filterText = "name = 'Bob' OR age > 1000"
        m.applyFilter()
        _ = await wait { !m.isLoading && m.totalCount != nil }
        check(m.baseRowCount == 1 && m.totalCount == 1, "pg filter -> \(m.baseRowCount) rows, count \(m.totalCount ?? -1)")
        m.toggleSort("name")
        _ = await wait { !m.isLoading }
        await snap("13-pg-filtered")
        m.clearFilter()
        _ = await wait { !m.isLoading }

        m.mode = .structure
        await snap("14-pg-structure")
        m.mode = .ddl
        check(m.structure?.ddl.contains("CREATE TABLE") == true, "pg DDL generated")
        await snap("15-pg-ddl")
        m.mode = .data

        let q = await runQuery(s, db: "postgres", schema: "shop", """
        -- multi statement
        SELECT id, name, age, meta, tags FROM users ORDER BY id;
        SELECT 1 AS one, 'two' AS two, now() AS ts;
        UPDATE users SET age = age WHERE id = 1;
        """)
        check(q.results.count == 3 && q.error == nil, "pg script ran 3 statements")
        q.selectedResultID = q.results.first?.id
        await snap("16-pg-query")


        q.text = "SELECT * FROM users;\n\nSELECT count(*) FROM orders;"
        q.selectedRange = NSRange(location: (q.text as NSString).length - 3, length: 0)
        q.runCurrent()
        _ = await wait { !q.isRunning }
        check(q.results.count == 1 && q.results[0].columns.first?.name == "count", "pg run current statement")

        _ = await runQuery(s, db: nil, "SELECT * FROM does_not_exist;")
        check(q.error != nil, "pg error surfaced: \(q.error ?? "")")
        await snap("17-pg-error")

        q.explain()
        _ = await wait { !q.isRunning }
        s.openProcesses()
        if let tab = s.selectedTab, case .processes(let p) = tab.content {
            _ = await wait { p.result != nil }
            check((p.result?.rows.count ?? 0) > 0, "pg server activity rows \(p.result?.rows.count ?? 0)")
        }
        await snap("18-pg-activity")
    }

    static func mysql(_ app: AppModel) async {
        guard let s = await connect(.mysql, app) else { return }
        if let db = s.databases.first(where: { $0.title == "smoke" }) {
            db.isExpanded = true
            await s.loadChildren(db)
            check(db.children?.contains { $0.title == "users" } == true, "mysql tree shows smoke.users")
        }
        guard let m = await openTable(s, TableRef(database: "smoke", schema: nil, name: "users", kind: .table)) else { return }
        _ = await wait { m.totalCount != nil }
        await snap("20-mysql-table")
        let ageCol = col(m, "age")
        let old = m.value(row: 0, column: ageCol)
        m.setValue("99", row: 0, column: ageCol)
        check(await commitAndWait(m), "mysql commit")
        check(m.value(row: 0, column: ageCol) == "99", "mysql value persisted")
        m.setValue(old, row: 0, column: ageCol)
        check(await commitAndWait(m), "mysql revert")
        m.mode = .structure
        await snap("21-mysql-structure")
        m.mode = .data

        let q = await runQuery(s, db: "smoke", """
        SHOW TABLES;
        SELECT u.name, count(o.id) AS orders FROM users u LEFT JOIN orders o ON o.user_id = u.id GROUP BY u.name;
        USE shop;
        """)
        check(q.error == nil && q.results.count == 3, "mysql script ok")
        check(q.database == "shop", "mysql USE switched tab database to \(q.database ?? "nil")")
        q.selectedResultID = q.results[1].id
        await snap("22-mysql-query")
    }

    static func mongo(_ app: AppModel) async {
        guard let s = await connect(.mongodb, app) else { return }
        if let db = s.databases.first(where: { $0.title == "smoke" }) {
            db.isExpanded = true
            await s.loadChildren(db)
        }
        let ref = TableRef(database: "smoke", schema: nil, name: "users", kind: .collection)
        guard let m = await openTable(s, ref) else { return }
        _ = await wait { m.totalCount != nil }
        let before = m.totalCount ?? 0
        await snap("30-mongo-collection")

        do {
            try await m.saveDocument(original: nil, text: "{ name: 'AutoTest', age: NumberInt(7), when: ISODate('2025-01-01T00:00:00Z') }")
            _ = await wait { !m.isLoading }
            _ = await wait { m.totalCount == before + 1 }
            check(m.totalCount == before + 1, "mongo insert document")
        } catch { check(false, "mongo insert: \(error)") }

        let nameCol = col(m, "name"), ageCol = col(m, "age")
        if let r = (0..<m.baseRowCount).first(where: { m.value(row: $0, column: nameCol) == "AutoTest" }) {
            m.setValue("8", row: r, column: ageCol)
            check(await commitAndWait(m), "mongo field update")
            if let r2 = (0..<m.baseRowCount).first(where: { m.value(row: $0, column: nameCol) == "AutoTest" }) {
                check(m.value(row: r2, column: ageCol) == "8", "mongo field value \(m.value(row: r2, column: ageCol) ?? "nil")")
                m.deleteRows(IndexSet(integer: r2))
                check(await commitAndWait(m), "mongo delete document")
                check(m.totalCount == before, "mongo count restored")
            }
        } else { check(false, "mongo inserted doc visible") }

        m.filterText = "{ age: { $gte: 30 } }"
        m.applyFilter()
        _ = await wait { !m.isLoading && m.totalCount != nil }
        check(m.baseRowCount >= 1, "mongo filter rows \(m.baseRowCount)")
        m.clearFilter()
        _ = await wait { !m.isLoading }
        m.mode = .structure
        await snap("31-mongo-structure")
        m.mode = .data

        let q = await runQuery(s, db: "smoke", """
        db.users.find({ age: { $gte: 30 } }).sort({ age: -1 })

        db.users.aggregate([{ $group: { _id: null, avgAge: { $avg: "$age" }, n: { $sum: 1 } } }])
        """)
        check(q.error == nil && q.results.count == 2, "mongo script ran 2 commands")
        q.selectedResultID = q.results.first?.id
        await snap("32-mongo-query")
        q.showJSON = true
        await snap("33-mongo-json")
        q.showJSON = false

        q.text = "show collections\n\ndb.users.countDocuments({})"
        q.selectedRange = NSRange(location: 2, length: 0)
        q.runCurrent()
        _ = await wait { !q.isRunning }
        check(q.results.count == 1 && q.error == nil, "mongo run current block")
    }
}
#endif
