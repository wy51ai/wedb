import AppKit
import SwiftUI
import WeDBCore

enum CodeLanguage: Equatable {
    case sql(SQLDialect)
    case mongo
    case redis
    case http
    case json
    case plain

    static func == (a: CodeLanguage, b: CodeLanguage) -> Bool {
        switch (a, b) {
        case (.sql(let x), .sql(let y)): return x == y
        case (.mongo, .mongo), (.redis, .redis), (.http, .http), (.json, .json), (.plain, .plain): return true
        default: return false
        }
    }
}

enum EditorRunScope {
    case current
    case all
}

/// Plain-text code editor backed by NSTextView, with highlighting, line numbers and completion.
struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    var language: CodeLanguage
    var isEditable = true
    var wrapLines = true
    var showLineNumbers = true
    var completions: (() -> [String])?
    var onRun: ((EditorRunScope) -> Void)?
    var onSelectionChange: ((NSRange) -> Void)?
    /// Changing this value moves keyboard focus into the editor.
    var focusToken = 0

    @AppStorage("editorFontSize") private var fontSize = 13.0

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        layout.addTextContainer(container)
        let tv = EditorTextView(frame: .zero, textContainer: container)
        tv.coordinator = context.coordinator
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.textContainerInset = NSSize(width: 4, height: 6)
        tv.backgroundColor = .textBackgroundColor
        tv.drawsBackground = true
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]

        let scroll = NSScrollView()
        // SwiftUI otherwise insets the content under the toolbar, offsetting text from the line-number ruler.
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        scroll.documentView = tv
        context.coordinator.textView = tv
        applyWrap(tv, scroll: scroll)

        if showLineNumbers {
            let ruler = LineNumberRuler(textView: tv, scrollView: scroll)
            scroll.verticalRulerView = ruler
            scroll.hasVerticalRuler = true
            scroll.rulersVisible = true
            context.coordinator.ruler = ruler
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.boundsChanged(_:)),
                                                   name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        }

        tv.string = text
        tv.isEditable = isEditable
        tv.isSelectable = true
        context.coordinator.applyFont()
        context.coordinator.highlight()
        return scroll
    }

    private func applyWrap(_ tv: NSTextView, scroll: NSScrollView) {
        if wrapLines {
            tv.isHorizontallyResizable = false
            tv.textContainer?.widthTracksTextView = true
            tv.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
            scroll.hasHorizontalScroller = false
        } else {
            tv.isHorizontallyResizable = true
            tv.textContainer?.widthTracksTextView = false
            tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            scroll.hasHorizontalScroller = true
        }
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        let old = c.parent
        c.parent = self
        guard let tv = c.textView else { return }
        if tv.string != text {
            let sel = tv.selectedRanges
            tv.string = text
            let len = (text as NSString).length
            tv.selectedRanges = sel.map { v in
                let r = v.rangeValue
                return NSValue(range: NSRange(location: min(r.location, len), length: 0))
            }
            c.highlight()
            c.ruler?.needsDisplay = true
        }
        if tv.isEditable != isEditable { tv.isEditable = isEditable }
        if old.wrapLines != wrapLines { applyWrap(tv, scroll: scroll) }
        if old.language != language { c.highlight() }
        if c.appliedFontSize != fontSize { c.applyFont() }
        if old.focusToken != focusToken {
            DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor
        weak var textView: EditorTextView?
        weak var ruler: LineNumberRuler?
        var appliedFontSize = 0.0
        private var isHighlighting = false

        init(_ parent: CodeEditor) {
            self.parent = parent
        }

        var font: NSFont { NSFont.monospacedSystemFont(ofSize: appliedFontSize, weight: .regular) }

        func applyFont() {
            appliedFontSize = parent.fontSize
            guard let tv = textView else { return }
            tv.font = font
            tv.typingAttributes = [.font: font, .foregroundColor: NSColor.textColor]
            highlight()
            ruler?.needsDisplay = true
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.text = tv.string
            highlight()
            ruler?.needsDisplay = true
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.onSelectionChange?(tv.selectedRange())
        }

        @objc func boundsChanged(_ n: Notification) {
            ruler?.needsDisplay = true
        }

        func textView(_ textView: NSTextView, completions words: [String], forPartialWordRange charRange: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
            let partial = (textView.string as NSString).substring(with: charRange)
            guard !partial.isEmpty else { return [] }
            var candidates = parent.completions?() ?? []
            candidates += Highlighter.keywords(for: parent.language).map { partial.first?.isLowercase == true ? $0.lowercased() : $0 }
            var seen = Set<String>()
            let lower = partial.lowercased()
            let matches = candidates.filter { $0.lowercased().hasPrefix(lower) && $0 != partial && seen.insert($0).inserted }
            index?.pointee = -1
            return matches.sorted { $0.count == $1.count ? $0 < $1 : $0.count < $1.count }
        }

        func highlight() {
            guard let tv = textView, let storage = tv.textStorage, !isHighlighting else { return }
            isHighlighting = true
            defer { isHighlighting = false }
            let ns = storage.string as NSString
            let full = NSRange(location: 0, length: ns.length)
            storage.beginEditing()
            storage.setAttributes([.font: font, .foregroundColor: NSColor.textColor], range: full)
            if ns.length < 400_000 && parent.language != .plain {
                for token in Highlighter.tokens(ns, language: parent.language) {
                    storage.addAttribute(.foregroundColor, value: token.kind.color, range: token.range)
                }
            }
            storage.endEditing()
        }
    }
}

final class EditorTextView: NSTextView {
    weak var coordinator: CodeEditor.Coordinator?

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, mods.contains(.command), let onRun = coordinator?.parent.onRun {
            onRun(mods.contains(.shift) ? .all : .current)
            return
        }
        if event.keyCode == 49, mods == .control { // ctrl+space
            complete(nil)
            return
        }
        super.keyDown(with: event)
    }

    override func insertNewline(_ sender: Any?) {
        // Keep the previous line's indentation.
        let ns = string as NSString
        let sel = selectedRange()
        let lineRange = ns.lineRange(for: NSRange(location: sel.location, length: 0))
        let line = ns.substring(with: NSRange(location: lineRange.location, length: sel.location - lineRange.location))
        let indent = String(line.prefix { $0 == " " || $0 == "\t" })
        super.insertNewline(sender)
        if !indent.isEmpty { insertText(indent, replacementRange: selectedRange()) }
    }

    override func insertTab(_ sender: Any?) {
        insertText("    ", replacementRange: selectedRange())
    }
}

final class LineNumberRuler: NSRulerView {
    weak var textView: NSTextView?

    init(textView: NSTextView, scrollView: NSScrollView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 36
        // Since macOS 14 views do not clip by default; the ruler would paint over the text and the views above it.
        clipsToBounds = true
    }

    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    // The default implementation also strokes a border line between the ruler and the text.
    override func draw(_ dirtyRect: NSRect) {
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        let area = rect.intersection(bounds)
        NSColor.textBackgroundColor.setFill()
        area.fill()

        let ns = tv.string as NSString
        let fontSize = max(9, (tv.font?.pointSize ?? 13) - 2)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let visible = tv.visibleRect
        let inset = tv.textContainerInset.height
        let glyphRange = lm.glyphRange(forBoundingRect: visible, in: tc)
        let charRange = lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

        var line = 1
        if charRange.location > 0 {
            ns.enumerateSubstrings(in: NSRange(location: 0, length: charRange.location), options: [.byLines, .substringNotRequired]) { _, _, _, _ in line += 1 }
            // enumerateSubstrings counts a trailing partial line; correct for starting exactly at a line start.
            let prev = ns.character(at: charRange.location - 1)
            if prev != 10 && prev != 13 { line -= 1 }
        }

        func draw(_ number: Int, y: CGFloat, height: CGFloat) {
            let s = "\(number)" as NSString
            let size = s.size(withAttributes: attrs)
            let p = convert(NSPoint(x: 0, y: y), from: tv)
            s.draw(at: NSPoint(x: ruleThickness - size.width - 6, y: p.y + (height - size.height) / 2), withAttributes: attrs)
        }

        var idx = charRange.location
        let end = NSMaxRange(charRange)
        if ns.length == 0 {
            draw(1, y: inset, height: tv.font?.boundingRectForFont.height ?? 16)
            return
        }
        while idx < end {
            let lineRange = ns.lineRange(for: NSRange(location: idx, length: 0))
            let glyphIdx = lm.glyphIndexForCharacter(at: lineRange.location)
            let fragment = lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
            draw(line, y: fragment.minY + inset, height: fragment.height)
            line += 1
            idx = NSMaxRange(lineRange)
            if lineRange.length == 0 { break }
        }
        let extra = lm.extraLineFragmentRect
        if extra.height > 0, NSMaxRange(charRange) >= ns.length {
            draw(line, y: extra.minY + inset, height: extra.height)
        }
        let digits = String(line).count
        let needed = CGFloat(max(3, digits)) * fontSize * 0.65 + 14
        if abs(needed - ruleThickness) > 1 {
            DispatchQueue.main.async { self.ruleThickness = needed }
        }
    }
}

// MARK: - Highlighting

enum TokenKind {
    case keyword, string, number, comment, identifier, function, operatorWord

    var color: NSColor {
        switch self {
        case .keyword: return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua]) != nil ? NSColor(srgbRed: 0.99, green: 0.37, blue: 0.64, alpha: 1) : NSColor(srgbRed: 0.61, green: 0.14, blue: 0.58, alpha: 1) }
        case .string: return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua]) != nil ? NSColor(srgbRed: 0.99, green: 0.42, blue: 0.36, alpha: 1) : NSColor(srgbRed: 0.77, green: 0.10, blue: 0.09, alpha: 1) }
        case .number: return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua]) != nil ? NSColor(srgbRed: 0.82, green: 0.75, blue: 0.41, alpha: 1) : NSColor(srgbRed: 0.11, green: 0.0, blue: 0.81, alpha: 1) }
        case .comment: return .secondaryLabelColor
        case .identifier: return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua]) != nil ? NSColor(srgbRed: 0.41, green: 0.78, blue: 0.86, alpha: 1) : NSColor(srgbRed: 0.04, green: 0.41, blue: 0.47, alpha: 1) }
        case .function: return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua]) != nil ? NSColor(srgbRed: 0.40, green: 0.73, blue: 1.0, alpha: 1) : NSColor(srgbRed: 0.20, green: 0.38, blue: 0.70, alpha: 1) }
        case .operatorWord: return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua]) != nil ? NSColor(srgbRed: 0.63, green: 0.51, blue: 0.97, alpha: 1) : NSColor(srgbRed: 0.42, green: 0.21, blue: 0.66, alpha: 1) }
        }
    }
}

enum Highlighter {
    struct Token {
        var range: NSRange
        var kind: TokenKind
    }

    static let sqlKeywords: [String] = """
    SELECT FROM WHERE AND OR NOT IN IS NULL LIKE ILIKE BETWEEN EXISTS AS ON JOIN LEFT RIGHT INNER OUTER FULL CROSS NATURAL USING \
    GROUP BY ORDER HAVING LIMIT OFFSET UNION ALL DISTINCT INSERT INTO VALUES UPDATE SET DELETE CREATE TABLE VIEW INDEX UNIQUE \
    PRIMARY KEY FOREIGN REFERENCES DROP ALTER ADD COLUMN RENAME TO TRUNCATE CASE WHEN THEN ELSE END ASC DESC DEFAULT CHECK \
    CONSTRAINT IF CASCADE RESTRICT BEGIN COMMIT ROLLBACK TRANSACTION WITH RECURSIVE RETURNING EXPLAIN ANALYZE SHOW USE DATABASE \
    SCHEMA GRANT REVOKE TRUE FALSE INTERVAL FUNCTION PROCEDURE TRIGGER RETURNS LANGUAGE REPLACE TEMPORARY TEMP SEQUENCE \
    MATERIALIZED REFRESH VACUUM COPY EXCEPT INTERSECT FETCH FIRST NEXT ROWS ONLY OVER PARTITION WINDOW LATERAL COALESCE NULLIF \
    CAST EXTRACT FOR AUTO_INCREMENT AUTOINCREMENT ENGINE CHARSET COLLATE DESCRIBE DELIMITER CALL DECLARE ENUM COMMENT NULLS ANY SOME \
    PRAGMA ATTACH DETACH QUERY PLAN PREWHERE FINAL SAMPLE FORMAT SETTINGS MERGETREE \
    INT INTEGER BIGINT SMALLINT SERIAL BIGSERIAL VARCHAR CHAR TEXT BOOLEAN BOOL DATE TIME TIMESTAMP TIMESTAMPTZ NUMERIC DECIMAL \
    REAL FLOAT DOUBLE PRECISION JSON JSONB UUID BYTEA BLOB TINYINT MEDIUMINT LONGTEXT DATETIME STRING UINT64 UINT32 INT64 INT32 FLOAT64 NULLABLE \
    COUNT SUM AVG MIN MAX NOW
    """.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)

    static let mongoKeywords: [String] = [
        "db", "find", "findOne", "aggregate", "countDocuments", "estimatedDocumentCount", "distinct", "insertOne", "insertMany",
        "updateOne", "updateMany", "replaceOne", "deleteOne", "deleteMany", "findOneAndUpdate", "findOneAndReplace",
        "findOneAndDelete", "createIndex", "dropIndex", "getIndexes", "drop", "stats", "renameCollection", "createCollection",
        "getCollection", "getCollectionNames", "runCommand", "adminCommand", "sort", "limit", "skip", "projection", "count",
        "show", "dbs", "collections", "use", "ObjectId", "ISODate", "NumberLong", "NumberInt", "NumberDecimal", "UUID",
        "true", "false", "null", "$match", "$group", "$project", "$sort", "$limit", "$skip", "$unwind", "$lookup", "$set",
        "$unset", "$inc", "$push", "$pull", "$addToSet", "$in", "$nin", "$eq", "$ne", "$gt", "$gte", "$lt", "$lte",
        "$and", "$or", "$not", "$exists", "$regex", "$sum", "$avg", "$min", "$max", "$count", "$addFields", "$facet",
    ]

    static let redisKeywords: [String] = [
        "PING", "ECHO", "INFO", "DBSIZE", "SELECT", "KEYS", "SCAN", "TYPE", "TTL", "PTTL", "EXPIRE", "PERSIST", "EXISTS", "DEL", "UNLINK", "RENAME",
        "GET", "SET", "MGET", "MSET", "INCR", "DECR", "INCRBY", "APPEND", "STRLEN", "GETRANGE",
        "HGET", "HSET", "HMGET", "HGETALL", "HDEL", "HKEYS", "HVALS", "HLEN", "HEXISTS", "HSCAN",
        "LPUSH", "RPUSH", "LPOP", "RPOP", "LRANGE", "LLEN", "LINDEX", "LSET", "LREM",
        "SADD", "SREM", "SMEMBERS", "SCARD", "SISMEMBER", "SSCAN",
        "ZADD", "ZREM", "ZRANGE", "ZREVRANGE", "ZSCORE", "ZCARD", "ZCOUNT", "ZSCAN",
        "XADD", "XRANGE", "XLEN", "XDEL", "CLIENT", "CONFIG", "FLUSHDB", "MEMORY", "OBJECT", "ACL", "CLUSTER", "SLOWLOG",
    ]

    static let httpKeywords: [String] = [
        "GET", "POST", "PUT", "DELETE", "HEAD", "true", "false", "null",
        "_search", "_count", "_mapping", "_settings", "_doc", "_bulk", "_cat", "_cluster", "_tasks",
        "query", "match", "match_all", "term", "terms", "range", "bool", "must", "filter", "should", "aggs", "sort", "size", "from",
    ]

    static let sqlKeywordSet = Set(sqlKeywords)
    static let redisKeywordSet = Set(redisKeywords)
    static let httpVerbSet: Set<String> = ["GET", "POST", "PUT", "DELETE", "HEAD"]

    static func keywords(for language: CodeLanguage) -> [String] {
        switch language {
        case .sql: return sqlKeywords
        case .mongo: return mongoKeywords
        case .redis: return redisKeywords
        case .http: return httpKeywords
        default: return []
        }
    }

    static func tokens(_ s: NSString, language: CodeLanguage) -> [Token] {
        var out: [Token] = []
        let n = s.length
        var i = 0
        let isSQL: Bool
        var backslashEscapes = false
        var hashComments = false
        var dollarQuoting = false
        switch language {
        case .sql(let d):
            isSQL = true
            backslashEscapes = (d == .mysql || d == .clickhouse)
            hashComments = (d == .mysql || d == .clickhouse)
            dollarQuoting = (d == .postgres)
        case .redis:
            isSQL = false
            hashComments = true
            backslashEscapes = true
        case .http:
            isSQL = false
            hashComments = true
            backslashEscapes = true
        default:
            isSQL = false
            backslashEscapes = true
        }
        func ch(_ k: Int) -> unichar { k < n ? s.character(at: k) : 0 }
        func isWordStart(_ c: unichar) -> Bool {
            (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c > 127 || (!isSQL && c == 36)
        }
        func isWord(_ c: unichar) -> Bool { isWordStart(c) || (c >= 48 && c <= 57) || c == 36 }
        func isDigit(_ c: unichar) -> Bool { c >= 48 && c <= 57 }

        while i < n {
            let c = ch(i)
            // Line comments
            if (isSQL && c == 45 && ch(i + 1) == 45) || (hashComments && c == 35) || (!isSQL && c == 47 && ch(i + 1) == 47) {
                let start = i
                while i < n && ch(i) != 10 { i += 1 }
                out.append(Token(range: NSRange(location: start, length: i - start), kind: .comment))
                continue
            }
            // Block comments
            if c == 47 && ch(i + 1) == 42 {
                let start = i
                i += 2
                while i < n && !(ch(i) == 42 && ch(i + 1) == 47) { i += 1 }
                i = min(n, i + 2)
                out.append(Token(range: NSRange(location: start, length: i - start), kind: .comment))
                continue
            }
            // Dollar quoting (Postgres)
            if dollarQuoting && c == 36 {
                var j = i + 1
                while j < n && (isWord(ch(j)) && ch(j) != 36) { j += 1 }
                if j < n && ch(j) == 36 {
                    let tag = s.substring(with: NSRange(location: i, length: j - i + 1))
                    let close = s.range(of: tag, options: [], range: NSRange(location: j + 1, length: n - j - 1))
                    let end = close.location == NSNotFound ? n : NSMaxRange(close)
                    out.append(Token(range: NSRange(location: i, length: end - i), kind: .string))
                    i = end
                    continue
                }
            }
            // Strings and quoted identifiers
            if c == 39 || c == 34 || c == 96 {
                let start = i
                i += 1
                while i < n {
                    let d = ch(i)
                    if d == 92 && (backslashEscapes || !isSQL) && c != 96 { i += 2; continue }
                    if d == c {
                        if ch(i + 1) == c && isSQL { i += 2; continue }
                        i += 1
                        break
                    }
                    i += 1
                }
                i = min(i, n)
                let kind: TokenKind = (isSQL && c != 39) ? .identifier : ((language == .json || language == .http) && isKeyPosition(s, after: i) ? .identifier : .string)
                out.append(Token(range: NSRange(location: start, length: i - start), kind: kind))
                continue
            }
            if isDigit(c) && (i == 0 || !isWord(ch(i - 1))) {
                let start = i
                while i < n && (isDigit(ch(i)) || ch(i) == 46 || ch(i) == 101 || ch(i) == 69 || ch(i) == 120 || (ch(i) >= 97 && ch(i) <= 102)) { i += 1 }
                out.append(Token(range: NSRange(location: start, length: i - start), kind: .number))
                continue
            }
            if isWordStart(c) {
                let start = i
                while i < n && isWord(ch(i)) { i += 1 }
                let word = s.substring(with: NSRange(location: start, length: i - start))
                let range = NSRange(location: start, length: i - start)
                switch language {
                case .sql:
                    if sqlKeywordSet.contains(word.uppercased()) { out.append(Token(range: range, kind: .keyword)) }
                    else if ch(i) == 40 { out.append(Token(range: range, kind: .function)) }
                case .mongo:
                    if word.hasPrefix("$") { out.append(Token(range: range, kind: .operatorWord)) }
                    else if ["db", "true", "false", "null", "show", "use", "new"].contains(word) { out.append(Token(range: range, kind: .keyword)) }
                    else if ch(i) == 40 { out.append(Token(range: range, kind: .function)) }
                case .redis:
                    if redisKeywordSet.contains(word.uppercased()) { out.append(Token(range: range, kind: .keyword)) }
                case .http:
                    if httpVerbSet.contains(word.uppercased()) && (start == 0 || ch(start - 1) == 10) {
                        out.append(Token(range: range, kind: .keyword))
                        var p = i
                        while p < n && (ch(p) == 32 || ch(p) == 9) { p += 1 }
                        let pathStart = p
                        while p < n && ch(p) != 10 && ch(p) != 13 { p += 1 }
                        if p > pathStart {
                            out.append(Token(range: NSRange(location: pathStart, length: p - pathStart), kind: .function))
                            i = p
                        }
                    } else if ["true", "false", "null"].contains(word) {
                        out.append(Token(range: range, kind: .keyword))
                    }
                case .json:
                    if ["true", "false", "null"].contains(word) { out.append(Token(range: range, kind: .keyword)) }
                default: break
                }
                continue
            }
            i += 1
        }
        return out
    }

    private static func isKeyPosition(_ s: NSString, after i: Int) -> Bool {
        var j = i
        while j < s.length, let sc = UnicodeScalar(s.character(at: j)), CharacterSet.whitespaces.contains(sc) { j += 1 }
        return j < s.length && s.character(at: j) == 58
    }
}
