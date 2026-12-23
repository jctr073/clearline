import AppKit
import ClearlineCore

enum TableCommand {
    case insert, paste, pasteGenerated, exit, deleteTable
    case rowAbove, rowBelow, nextRow, columnBefore, columnAfter, deleteRow, deleteColumn
    case left, center, right, header
}

/// Each cell owns one paragraph including its terminator. Rebuild only the
/// affected table, never round-trip its attributed runs through plain strings.
@MainActor
struct RichTable {
    private(set) var rows: [[NSAttributedString]]
    private(set) var range: NSRange
    private var row = 0
    private var column = 0
    private let size: CGFloat
    private var columns: Int { rows[0].count }

    static func block(_ text: NSAttributedString, at index: Int) -> NSTextTableBlock? {
        guard index >= 0, index < text.length else { return nil }
        let style = text.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle
        return style?.textBlocks.last as? NSTextTableBlock
    }

    static func allowsTyping(in text: NSAttributedString, range: NSRange, replacement: String) -> Bool {
        guard NSMaxRange(range) <= text.length else { return false }
        let source = text.string as NSString
        if block(text, at: range.location) != nil {
            let cell = source.paragraphRange(for: NSRange(location: range.location, length: 0))
            return NSMaxRange(range) < NSMaxRange(cell) && !replacement.contains(where: \.isNewline)
        }
        if range.length == 0 { return true }
        // Deleting the newline just before a table would merge it into the preceding paragraph.
        if block(text, at: NSMaxRange(range)) != nil { return false }
        var safe = true
        text.enumerateAttribute(.paragraphStyle, in: range) { value, _, stop in
            if (value as? NSParagraphStyle)?.textBlocks.isEmpty == false { safe = false; stop.pointee = true }
        }
        return safe
    }

    init(cells: [[String]], replacing range: NSRange, size: CGFloat) throws {
        guard let width = cells.first?.count, (1...20).contains(width), (1...201).contains(cells.count),
              cells.allSatisfy({ $0.count == width }) else { throw MarkdownTable.ImportError.tooLarge }
        self.size = size
        self.range = range
        let body = Self.cellAttributes(size)
        rows = cells.map { line in line.map { NSAttributedString(string: $0 + "\n", attributes: body) } }
        formatHeader()
    }

    init(in text: NSAttributedString, selection: NSRange, size: CGFloat) throws {
        guard let block = Self.block(text, at: selection.location) else { throw EditError.stale }
        let table = block.table
        let source = text.string as NSString
        let width = table.numberOfColumns
        guard (1...20).contains(width) else { throw MarkdownTable.ImportError.tooLarge }
        var start = source.paragraphRange(for: NSRange(location: selection.location, length: 0)).location
        while start > 0, Self.block(text, at: start - 1)?.table === table {
            start = source.paragraphRange(for: NSRange(location: start - 1, length: 0)).location
        }
        var offset = start
        var result: [[NSAttributedString]] = []
        var line: [NSAttributedString] = []
        while let cell = Self.block(text, at: offset), cell.table === table {
            let paragraph = source.paragraphRange(for: NSRange(location: offset, length: 0))
            guard cell.rowSpan == 1, cell.columnSpan == 1, cell.startingRow == result.count,
                  cell.startingColumn == line.count, source.character(at: NSMaxRange(paragraph)-1) == 10 else {
                throw TableError.unsupported
            }
            guard result.count <= 200 else { throw MarkdownTable.ImportError.tooLarge }
            line.append(text.attributedSubstring(from: paragraph))
            if line.count == width { result.append(line); line = [] }
            offset = NSMaxRange(paragraph)
        }
        guard !result.isEmpty, line.isEmpty, NSMaxRange(selection) <= offset else { throw TableError.unsupported }
        rows = result
        range = NSRange(location: start, length: offset - start)
        row = block.startingRow
        column = block.startingColumn
        self.size = size
    }

    enum TableError: String, LocalizedError {
        case unsupported = "Choose a simple table with one paragraph per cell and no merged cells."
        case last = "The table must have at least one row and one column. Use Delete Table to remove it."
        case location = "Place the cursor in a normal paragraph outside a list or table."
        var errorDescription: String? { rawValue }
    }

    private mutating func formatHeader() {
        rows[0] = rows[0].map { original in
            let copy = NSMutableAttributedString(attributedString: original)
            original.enumerateAttribute(.font, in: NSRange(location: 0, length: original.length)) { font, range, _ in
                let base = font as? NSFont ?? NSFont.systemFont(ofSize: size)
                copy.addAttribute(.font, value: NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask), range: range)
            }
            return copy
        }
    }

    private static func cellAttributes(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
        var attributes = RichContent.body(size)
        attributes[.paragraphStyle] = NSParagraphStyle.default
        return attributes
    }

    private func blank(alignedTo original: NSAttributedString? = nil) -> NSAttributedString {
        var attrs = Self.cellAttributes(size)
        if let original, let paragraph = original.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.alignment = paragraph.alignment
            attrs[.paragraphStyle] = p
        }
        return NSAttributedString(string: "\n", attributes: attrs)
    }

    mutating func change(_ action: TableCommand) throws {
        switch action {
        case .rowAbove, .rowBelow, .nextRow:
            guard rows.count < 201 else { throw MarkdownTable.ImportError.tooLarge }
            let newRow = rows[row].map { blank(alignedTo: $0) }
            if action != .rowAbove { row += 1 }
            if action == .nextRow { column = 0 }
            rows.insert(newRow, at: row)
            if row == 0 { formatHeader() }
        case .columnBefore, .columnAfter:
            guard columns < 20 else { throw MarkdownTable.ImportError.tooLarge }
            if action == .columnAfter { column += 1 }
            let value = blank()
            for i in rows.indices { rows[i].insert(value, at: column) }
            formatHeader()
        case .deleteRow:
            guard rows.count > 1 else { throw TableError.last }
            rows.remove(at: row)
            if row == 0 { formatHeader() }
            row = min(row, rows.count - 1)
        case .deleteColumn:
            guard columns > 1 else { throw TableError.last }
            for i in rows.indices { rows[i].remove(at: column) }
            column = min(column, columns - 1)
        case .left, .center, .right:
            for i in rows.indices {
                let value = NSMutableAttributedString(attributedString: rows[i][column])
                let p = value.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
                let style = p?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                style.alignment = action == .center ? .center : action == .right ? .right : .left
                value.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: value.length))
                rows[i][column] = value
            }
        case .header: formatHeader()
        default: throw EditError.stale
        }
    }

    func rendered() -> (text: NSAttributedString, caret: Int) {
        let table = MarkdownRenderer.makeTable(columns: columns)
        let result = NSMutableAttributedString()
        var caret = 0
        for (r, line) in rows.enumerated() {
            for (c, original) in line.enumerated() {
                if r == row && c == column { caret = result.length }
                let value = NSMutableAttributedString(attributedString: original)
                let p = value.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
                let style = p?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                let block = MarkdownRenderer.tableCell(table: table, row: r, column: c)
                style.textBlocks = [block]
                value.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: value.length))
                result.append(value)
            }
        }
        return (result, caret)
    }
}

extension AppState {
    func richTable(_ action: TableCommand) {
        guard let document = current, document.format == .rtf, editor.documentID == document.id,
              let view = editor.textView, view.isEditable, !view.hasMarkedText(), let text = view.textStorage,
              document.text.utf16.elementsEqual(text.string.utf16) else { return }
        let selection = view.selectedRange()
        let size = preferences.textSize
        do {
            if [.insert, .paste, .pasteGenerated].contains(action) {
                guard selection.length == 0, RichTable.block(text, at: selection.location) == nil,
                      (view.typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.textLists.isEmpty != false else {
                    throw RichTable.TableError.location
                }
                let cells: [[String]]
                if action == .insert {
                    guard let values = requestTableSize() else { return }
                    cells = Array(repeating: Array(repeating: "", count: values.columns), count: values.rows)
                } else {
                    cells = try MarkdownTable.spreadsheetCells(NSPasteboard.general.string(forType: .string) ?? "", firstRowIsHeader: action == .paste)
                }
                try insertRichTable(cells, in: document, at: selection)
                return
            }
            var grid = try RichTable(in: text, selection: selection, size: size)
            if action == .exit {
                let end = NSMaxRange(grid.range)
                view.setSelectedRange(NSRange(location: end, length: 0))
                if end == text.length { view.typingAttributes = RichContent.body(size) }
                view.scrollRangeToVisible(view.selectedRange())
                view.window?.makeFirstResponder(view)
                return
            }
            if action == .deleteTable {
                let alert = NSAlert()
                alert.messageText = "Delete this table and its contents?"
                alert.addButton(withTitle: "Delete Table")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                try replaceGrid(grid.range, with: NSAttributedString(), caret: 0, document: document, name: "Delete table")
                return
            }
            try grid.change(action)
            let result = grid.rendered()
            try replaceGrid(grid.range, with: result.text, caret: result.caret, document: document, name: "Edit table")
        } catch { self.error = error.localizedDescription }
    }

    func insertRichTable(_ cells: [[String]], in document: WritingDocument, at selection: NSRange) throws {
        guard let storage = editor.textView?.textStorage, selection.length == 0, selection.location <= storage.length,
              RichTable.block(storage, at: selection.location) == nil else { throw RichTable.TableError.location }
        let grid = try RichTable(cells: cells, replacing: selection, size: preferences.textSize)
        let content = NSMutableAttributedString()
        if selection.location > 0, (storage.string as NSString).character(at: selection.location - 1) != 10 {
            content.append(NSAttributedString(string: "\n", attributes: storage.attributes(at: selection.location - 1, effectiveRange: nil)))
        }
        let offset = content.length
        content.append(grid.rendered().text)
        try replaceGrid(selection, with: content, caret: offset, document: document, name: "Insert table")
    }

    private func replaceGrid(_ range: NSRange, with content: NSAttributedString, caret: Int, document: WritingDocument, name: String) throws {
        guard let view = editor.textView, let storage = view.textStorage, view.isEditable, !view.hasMarkedText(),
              document.format == .rtf, editor.documentID == document.id, current?.id == document.id,
              current?.revision == document.revision, view.string.utf16.elementsEqual(document.text.utf16) else { throw EditError.stale }
        view.breakUndoCoalescing()
        view.undoManager?.beginUndoGrouping()
        defer { view.undoManager?.endUndoGrouping() }
        guard view.preflightStructure(range, with: content.string) else { throw EditError.stale }
        recordRevision(document, force: true)
        storage.replaceCharacters(in: range, with: content)
        view.setSelectedRange(NSRange(location: range.location + caret, length: 0))
        view.didChangeText()
        view.undoManager?.setActionName(name)
        view.scrollRangeToVisible(view.selectedRange())
        view.window?.makeFirstResponder(view)
    }

    private func requestTableSize() -> (columns: Int, rows: Int)? {
        let alert = NSAlert()
        alert.messageText = "Insert Table"
        alert.informativeText = "Choose 1–20 columns and 1–201 rows, including the header."
        let columns = NSTextField(string: "3"), rows = NSTextField(string: "4")
        let grid = NSGridView(views: [[NSTextField(labelWithString: "Columns"), columns], [NSTextField(labelWithString: "Rows"), rows]])
        grid.frame = NSRect(x: 0, y: 0, width: 220, height: 60)
        grid.column(at: 1).width = 105
        alert.accessoryView = grid
        alert.addButton(withTitle: "Insert")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = columns
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        guard let c = Int(columns.stringValue), let r = Int(rows.stringValue), (1...20).contains(c), (1...201).contains(r) else {
            error = alert.informativeText
            return nil
        }
        return (c, r)
    }
}


extension NSTextView {
    /// Structural commands validate the whole grid/revision before preflighting
    /// AppKit undo. Ordinary typing and paste still go through the cell guards.
    func preflightStructure(_ range: NSRange, with string: String) -> Bool {
        let editor = self as? ClearlineTextView
        editor?.editingStructure = true
        defer { editor?.editingStructure = false }
        return shouldChangeText(in: range, replacementString: string)
    }
}

extension ClearlineTextView {
    func updateTableWidth() {
        guard let scroll = enclosingScrollView as? WorkspaceScrollView, let text = textStorage else { return }
        var count = 0
        if isRichText {
            text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let cell = (value as? NSParagraphStyle)?.textBlocks.last as? NSTextTableBlock {
                    count = max(count, min(20, cell.table.numberOfColumns))
                }
            }
        }
        let minimum = count > 0 ? CGFloat(count * 116 + 86) : 0
        if scroll.minimumDocumentWidth != minimum {
            scroll.minimumDocumentWidth = minimum
            scroll.hasHorizontalScroller = minimum > 0
            scroll.fitTextWidth()
        }
    }

    func syncCellStyle() {
        let range = selectedRange()
        guard isRichText, range.length == 0, !hasMarkedText(), let text = textStorage,
              range.location <= text.length else { return }
        if let cell = RichTable.block(text, at: range.location) {
            let current = (typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.textBlocks.last
            if current !== cell { typingAttributes = text.attributes(at: range.location, effectiveRange: nil) }
        } else if (typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.textBlocks.isEmpty == false {
            typingAttributes = range.location < text.length ? text.attributes(at: range.location, effectiveRange: nil) :
                RichContent.body(state?.preferences.textSize ?? 18)
        }
    }

    func handleTableCommand(_ command: Selector) -> Bool {
        let index = selectedRange().location
        guard let text = textStorage, let cell = RichTable.block(text, at: index), let state else { return false }
        let source = text.string as NSString
        let range = source.paragraphRange(for: NSRange(location: index, length: 0))
        switch command {
        case #selector(NSResponder.insertNewline(_:)):
            state.richTable(.exit)
        case #selector(NSResponder.insertTab(_:)):
            let next = NSMaxRange(range)
            if RichTable.block(text, at: next)?.table === cell.table {
                setSelectedRange(NSRange(location: next, length: 0))
            } else { state.richTable(.nextRow) }
        case #selector(NSResponder.insertBacktab(_:)):
            if range.location > 0 {
                let previous = source.paragraphRange(for: NSRange(location: range.location - 1, length: 0))
                setSelectedRange(NSRange(location: previous.location, length: 0))
            }
        default: return false
        }
        scrollRangeToVisible(selectedRange())
        return true
    }
}
