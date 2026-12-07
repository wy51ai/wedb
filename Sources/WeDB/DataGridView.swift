import AppKit
import SwiftUI
import WeDBCore

struct GridMenuItem {
    var title: String
    var isEnabled = true
    var isSeparator = false
    var action: () -> Void = {}

    static var separator: GridMenuItem { GridMenuItem(title: "", isSeparator: true) }
}

enum GridCellState {
    case normal
    case edited
    case serverDefault
}

enum GridRowState {
    case normal
    case deleted
    case inserted
}

struct DataGridView: NSViewRepresentable {
    var columns: [ResultColumn]
    var rowCount: Int
    var reloadToken: Int
    var rowNumberOffset: Int = 0
    var editable: Bool = false
    var sortKeys: [SortKey] = []
    @Binding var selection: IndexSet
    var value: (Int, Int) -> String?
    var cellState: (Int, Int) -> GridCellState = { _, _ in .normal }
    var rowState: (Int) -> GridRowState = { _ in .normal }
    var onEdit: (Int, Int, String?) -> Void = { _, _, _ in }
    var onSort: ((String) -> Void)?
    var onOpenValue: (Int, Int) -> Void = { _, _ in }
    var onDeleteRows: ((IndexSet) -> Void)?
    var menuItems: (IndexSet, Int?) -> [GridMenuItem] = { _, _ in [] }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = GridTableView()
        table.coordinator = context.coordinator
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        // Vertical lines are drawn by GridTableView.drawGrid in a lighter color than the system grid.
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.rowHeight = 22
        table.style = .plain
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.target = context.coordinator
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        context.coordinator.table = table
        context.coordinator.rebuildColumns()
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let c = context.coordinator
        let old = c.parent
        c.parent = self
        if old.columns != columns || c.table?.tableColumns.count != columns.count + 1 {
            c.rebuildColumns()
            c.table?.reloadData()
        } else if old.reloadToken != reloadToken || old.rowCount != rowCount || old.rowNumberOffset != rowNumberOffset || old.editable != editable {
            c.table?.reloadData()
        }
        c.updateSortIndicators()
        if let table = c.table, table.selectedRowIndexes != selection {
            let valid = selection.filteredIndexSet { $0 < rowCount }
            table.selectRowIndexes(valid, byExtendingSelection: false)
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
        var parent: DataGridView
        weak var table: GridTableView?
        static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

        init(_ parent: DataGridView) {
            self.parent = parent
        }

        func rebuildColumns() {
            guard let table else { return }
            for c in table.tableColumns { table.removeTableColumn(c) }
            let num = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("#"))
            num.title = ""
            num.width = 44
            num.minWidth = 30
            num.isEditable = false
            num.headerCell.alignment = .right
            table.addTableColumn(num)
            let sampleCount = min(parent.rowCount, 60)
            for (i, col) in parent.columns.enumerated() {
                let tc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(i)"))
                tc.title = col.name
                tc.headerToolTip = col.typeName.isEmpty ? col.name : "\(col.name) \u{2014} \(col.typeName)"
                var width = Double((col.name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)]).width) + 28
                for r in 0..<sampleCount {
                    if let v = value(r, i) {
                        let s = Self.display(v)
                        width = max(width, Double(min(s.count, 60)) * 7.3 + 14)
                    }
                }
                tc.width = CGFloat(min(max(width, 60), 340))
                tc.minWidth = 40
                tc.maxWidth = 3000
                tc.isEditable = true
                table.addTableColumn(tc)
            }
        }

        func updateSortIndicators() {
            guard let table else { return }
            for tc in table.tableColumns {
                let key = parent.sortKeys.first { $0.column == tc.title }
                let image = key.map { NSImage(named: $0.ascending ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator") } ?? nil
                table.setIndicatorImage(image, in: tc)
            }
        }

        static func display(_ value: String) -> String {
            var s = value.count > 400 ? String(value.prefix(400)) + "\u{2026}" : value
            if s.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
                s = s.replacingOccurrences(of: "\r\n", with: "\u{23CE}").replacingOccurrences(of: "\n", with: "\u{23CE}").replacingOccurrences(of: "\r", with: "\u{23CE}").replacingOccurrences(of: "\t", with: " ")
            }
            return s
        }

        func columnIndex(_ tc: NSTableColumn?) -> Int? {
            guard let id = tc?.identifier.rawValue, id.hasPrefix("c"), let idx = Int(id.dropFirst()), idx < parent.columns.count else { return nil }
            return idx
        }

        /// AppKit can ask for cells using a stale row count while columns are being rebuilt.
        func isValid(row: Int, column: Int) -> Bool {
            row >= 0 && row < parent.rowCount && column >= 0 && column < parent.columns.count
        }

        func value(_ row: Int, _ column: Int) -> String? {
            isValid(row: row, column: column) ? parent.value(row, column) : nil
        }

        // MARK: Data source

        func numberOfRows(in tableView: NSTableView) -> Int { parent.rowCount }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, row < parent.rowCount else { return nil }
            if tableColumn.identifier.rawValue == "#" {
                let id = NSUserInterfaceItemIdentifier("rownum")
                let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? GridCell) ?? GridCell(identifier: id)
                cell.configure(text: String(parent.rowNumberOffset + row + 1), placeholder: nil, editable: false, state: .normal, isNumber: true, delegate: nil)
                return cell
            }
            guard let col = columnIndex(tableColumn) else { return nil }
            let id = NSUserInterfaceItemIdentifier("cell")
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? GridCell) ?? GridCell(identifier: id)
            let v = value(row, col)
            let state = parent.cellState(row, col)
            let placeholder = state == .serverDefault ? "DEFAULT" : "NULL"
            let isLong = v.map { $0.count > 400 || $0.contains("\n") || $0.contains("\r") } ?? false
            cell.configure(text: (state == .serverDefault ? nil : v).map(Self.display), placeholder: placeholder,
                           editable: parent.editable && !isLong && parent.rowState(row) != .deleted, state: state, isNumber: false, delegate: self)
            return cell
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let rv = GridRowView()
            rv.state = row < parent.rowCount ? parent.rowState(row) : .normal
            return rv
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let table else { return }
            let sel = table.selectedRowIndexes
            if parent.selection != sel {
                DispatchQueue.main.async { self.parent.selection = sel }
            }
        }

        func tableView(_ tableView: NSTableView, mouseDownInHeaderOf tableColumn: NSTableColumn) {
            guard columnIndex(tableColumn) != nil, let onSort = parent.onSort else { return }
            onSort(tableColumn.title)
        }

        @objc func doubleClicked(_ sender: Any?) {
            guard let table else { return }
            let row = table.clickedRow, colIdx = table.clickedColumn
            guard row >= 0, row < parent.rowCount, colIdx >= 0, let col = columnIndex(table.tableColumns[colIdx]) else { return }
            let v = value(row, col)
            let isLong = v.map { $0.count > 400 || $0.contains("\n") || $0.contains("\r") } ?? false
            if parent.editable && !isLong && parent.rowState(row) != .deleted {
                table.editColumn(colIdx, row: row, with: nil, select: true)
            } else {
                parent.onOpenValue(row, col)
            }
        }

        // MARK: Editing

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField, let table else { return }
            let row = table.row(for: field)
            let colIdx = table.column(for: field)
            guard row >= 0, row < parent.rowCount, colIdx >= 0, let col = columnIndex(table.tableColumns[colIdx]) else { return }
            let newText = field.stringValue
            let old = value(row, col)
            let wasDefault = parent.cellState(row, col) == .serverDefault
            if old == nil && newText.isEmpty && !wasDefault {
                return
            }
            if wasDefault && newText.isEmpty { return }
            if newText != old || wasDefault {
                parent.onEdit(row, col, newText)
            }
        }

        // MARK: Menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            let clicked = table.clickedRow
            var rows = table.selectedRowIndexes
            if clicked >= 0 && !rows.contains(clicked) {
                table.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
                rows = IndexSet(integer: clicked)
            }
            let colIdx = table.clickedColumn
            let col = colIdx >= 0 ? columnIndex(table.tableColumns[colIdx]) : nil
            for item in parent.menuItems(rows, col) {
                if item.isSeparator {
                    menu.addItem(.separator())
                    continue
                }
                let mi = NSMenuItem(title: item.title, action: item.isEnabled ? #selector(MenuAction.run(_:)) : nil, keyEquivalent: "")
                let target = MenuAction(item.action)
                mi.target = target
                mi.representedObject = target
                mi.isEnabled = item.isEnabled
                menu.addItem(mi)
            }
        }

        func copySelection() {
            guard let table else { return }
            let rows = table.selectedRowIndexes.filteredIndexSet { $0 < parent.rowCount }
            guard !rows.isEmpty else { return }
            let cols = table.tableColumns.compactMap { columnIndex($0) }
            let lines = rows.map { r in cols.map { value(r, $0) ?? "NULL" }.map { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\t") }
            let text = lines.joined(separator: "\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        func deleteSelection() {
            guard let table, let onDelete = parent.onDeleteRows else { return }
            let rows = table.selectedRowIndexes
            if !rows.isEmpty { onDelete(rows) }
        }
    }
}

final class MenuAction: NSObject {
    let block: () -> Void
    init(_ block: @escaping () -> Void) { self.block = block }
    @objc func run(_ sender: Any?) { block() }
}

final class GridTableView: NSTableView {
    weak var coordinator: DataGridView.Coordinator?

    static let lineColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.08)
            : NSColor(white: 0, alpha: 0.07)
    }

    override func drawGrid(inClipRect clipRect: NSRect) {
        Self.lineColor.setFill()
        for i in 0..<tableColumns.count {
            let r = rect(ofColumn: i)
            let line = NSRect(x: r.maxX - 1, y: clipRect.minY, width: 1, height: clipRect.height)
            if line.intersects(clipRect) { line.fill() }
        }
    }

    @objc func copy(_ sender: Any?) {
        coordinator?.copySelection()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 { // delete, forward delete
            coordinator?.deleteSelection()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76, selectedRowIndexes.count == 1 { // return
            let row = selectedRow
            if let idx = tableColumns.firstIndex(where: { $0.identifier.rawValue == "c0" }), coordinator?.parent.editable == true {
                editColumn(idx, row: row, with: nil, select: true)
                return
            }
        }
        super.keyDown(with: event)
    }
}

final class GridRowView: NSTableRowView {
    var state: GridRowState = .normal

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        switch state {
        case .deleted:
            NSColor.systemRed.withAlphaComponent(0.18).setFill()
            bounds.fill()
        case .inserted:
            NSColor.systemGreen.withAlphaComponent(0.16).setFill()
            bounds.fill()
        case .normal:
            break
        }
    }
}

final class GridCell: NSTableCellView {
    let field = NSTextField()
    let highlight = NSView()

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        highlight.wantsLayer = true
        highlight.translatesAutoresizingMaskIntoConstraints = false
        addSubview(highlight)
        field.isBordered = false
        field.drawsBackground = false
        field.font = DataGridView.Coordinator.font
        field.lineBreakMode = .byTruncatingTail
        field.cell?.truncatesLastVisibleLine = true
        field.usesSingleLineMode = true
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        textField = field
        NSLayoutConstraint.activate([
            highlight.leadingAnchor.constraint(equalTo: leadingAnchor),
            highlight.trailingAnchor.constraint(equalTo: trailingAnchor),
            highlight.topAnchor.constraint(equalTo: topAnchor),
            highlight.bottomAnchor.constraint(equalTo: bottomAnchor),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String?, placeholder: String?, editable: Bool, state: GridCellState, isNumber: Bool, delegate: NSTextFieldDelegate?) {
        field.stringValue = text ?? ""
        if text == nil, let placeholder {
            field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.tertiaryLabelColor,
            ])
        } else {
            field.placeholderAttributedString = nil
        }
        field.isEditable = editable
        field.delegate = delegate
        field.alignment = isNumber ? .right : .left
        field.textColor = isNumber ? .secondaryLabelColor : .labelColor
        field.font = isNumber ? NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular) : DataGridView.Coordinator.font
        switch state {
        case .edited:
            highlight.layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.28).cgColor
        case .serverDefault, .normal:
            highlight.layer?.backgroundColor = nil
        }
    }
}
