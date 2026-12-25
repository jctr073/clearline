import AppKit
import SwiftUI
import ClearlineCore

@MainActor
final class EditorBridge {
    weak var textView: NSTextView?
    var documentID: UUID?
    var showSource: (() -> Void)?
    func apply(_ suggestions: [Suggestion], document: WritingDocument, batch: Bool = false) throws {
        guard documentID == document.id, let textView, textView.isEditable, textView.string.utf16.elementsEqual(document.text.utf16), !textView.hasMarkedText() else { throw EditError.stale }
        let edits = try EditEngine.approved(suggestions, in: document, batch: batch)
        guard !edits.isEmpty else { return }
        guard edits.allSatisfy({ permits($0, in: document) }) else { throw RichTextError.structure }
        showSource?()
        let oldSelection = textView.selectedRange()
        var cursor = oldSelection.location
        textView.breakUndoCoalescing()
        textView.undoManager?.beginUndoGrouping()
        defer { textView.undoManager?.endUndoGrouping() }
        if edits.count == 1, let edit = edits.first, edit.rule == "openai.append" {
            guard textView.preflightStructure(edit.range.nsRange, with: edit.replacement) else { throw EditError.stale }
        } else {
            guard textView.shouldChangeText(inRanges: edits.map { NSValue(range: $0.range.nsRange) },
                                            replacementStrings: edits.map(\.replacement)) else { throw EditError.stale }
        }
        for edit in edits {
            if document.format == .rtf, let storage = textView.textStorage {
                let start = edit.range.location
                let attributes = start < storage.length ? storage.attributes(at: start, effectiveRange: nil) : textView.typingAttributes
                let value = NSMutableAttributedString(string: edit.replacement, attributes: attributes)
                if edit.rule == "openai.append" {
                    let body = RichContent.body((textView as? ClearlineTextView)?.state?.preferences.textSize ?? 18)
                    value.setAttributes(body, range: NSRange(location: 0, length: value.length))
                    if start > 0, !textView.string.hasSuffix("\n"), value.string.hasPrefix("\n") {
                        value.setAttributes(storage.attributes(at: start - 1, effectiveRange: nil), range: NSRange(location: 0, length: 1))
                    }
                }
                storage.replaceCharacters(in: edit.range.nsRange, with: value)
            } else {
                textView.textStorage?.replaceCharacters(in: edit.range.nsRange, with: edit.replacement)
            }
            if edit.range.location < cursor { cursor = max(edit.range.location, cursor + edit.replacement.utf16.count - edit.range.length) }
        }
        textView.didChangeText()
        textView.undoManager?.setActionName(edits.count == 1 ? "Accept suggestion" : "Accept mechanical corrections")
        textView.setSelectedRange(NSRange(location: min(cursor, textView.string.utf16.count), length: 0))
        textView.window?.makeFirstResponder(textView)
    }
    func reveal(_ range: NSRange) { showSource?(); textView?.setSelectedRange(range); textView?.scrollRangeToVisible(range) }
    func replaceAll(_ text: String, richText: Data? = nil, action: String) throws {
        guard let view = textView, !view.hasMarkedText(), view.isEditable else { throw EditError.stale }
        let content = try richText.map { try RichContent.decode($0, expected: text) }
        showSource?()
        let range = NSRange(location: 0, length: view.string.utf16.count)
        view.breakUndoCoalescing()
        view.undoManager?.beginUndoGrouping()
        defer { view.undoManager?.endUndoGrouping() }
        guard view.preflightStructure(range, with: text) else { throw EditError.stale }
        if view.isRichText {
            let size = (view as? ClearlineTextView)?.state?.preferences.textSize ?? 18
            view.textStorage?.setAttributedString(content ?? NSAttributedString(string: text, attributes: RichContent.body(size)))
        } else { view.textStorage?.replaceCharacters(in: range, with: text) }
        view.didChangeText()
        view.undoManager?.setActionName(action)
    }
    func copyAll() {
        guard let view = textView else { return }
        copy(NSRange(location: 0, length: view.string.utf16.count))
    }
    func copySelection() {
        guard let view = textView else { return }
        copy(view.selectedRange())
    }
    private func copy(_ range: NSRange) {
        guard let view = textView, let text = view.textStorage, NSMaxRange(range) <= text.length else { return }
        let board = NSPasteboard.general
        board.clearContents()
        if view.isRichText, let data = view.rtf(from: range) { board.setData(data, forType: .rtf) }
        board.setString((text.string as NSString).substring(with: range), forType: .string)
    }
    func format(_ command: RichCommand, document: WritingDocument) {
        guard textView?.string.utf16.elementsEqual(document.text.utf16) == true else { return }
        richFormat(command, document: document)
    }

    func format(_ kind: String, document: WritingDocument) {
        guard let view = textView, documentID == document.id, view.isEditable,
              view.string.utf16.elementsEqual(document.text.utf16), !view.hasMarkedText() else { return }
        if document.format == .rtf {
            // Retain the original Markdown toolbar shortcuts for rich documents.
            let commands: [String: RichCommand] = ["bold": .bold, "italic": .italic, "underline": .underline,
                                                    "heading": .heading2, "list": .bullet, "link": .link]
            if let command = commands[kind] { richFormat(command, document: document) }
            return
        }
        guard document.format == .md else { return }
        showSource?()
        let range = view.selectedRange(), selected = (view.string as NSString).substring(with: range)
        let replacement: String
        switch kind {
        case "bold": replacement = "**\(selected)**"
        case "italic": replacement = "*\(selected)*"
        case "heading": replacement = "## \(selected)"
        case "list": replacement = selected.components(separatedBy: "\n").map { "- " + $0 }.joined(separator: "\n")
        case "link": replacement = "[\(selected)](https://example.com)"
        default: return
        }
        view.insertText(replacement, replacementRange: range)
    }
}

struct NativeEditor: NSViewRepresentable {
    @ObservedObject var state: AppState
    let document: WritingDocument
    func makeCoordinator() -> Coordinator { Coordinator(state: state) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = WorkspaceScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.borderType = .noBorder
        let view = ClearlineTextView(frame: .zero)
        _ = view.layoutManager // Use the same TextKit 1 representation as our RTF reader.
        view.importsGraphics = false
        view.isRichText = document.format == .rtf; view.allowsUndo = true; view.isEditable = true; view.isSelectable = true
        view.isAutomaticSpellingCorrectionEnabled = false; view.isContinuousSpellCheckingEnabled = false; view.isGrammarCheckingEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false; view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false; view.isAutomaticTextReplacementEnabled = false
        view.drawsBackground = false; view.textColor = .labelColor; view.insertionPointColor = .labelColor
        view.textContainerInset = NSSize(width: 38, height: 20)
        view.minSize = NSSize(width: 0, height: 0); view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false; view.autoresizingMask = .width
        view.textContainer?.widthTracksTextView = true
        view.delegate = context.coordinator; view.state = state
        view.setAccessibilityLabel("Document editor")
        scroll.documentView = view; context.coordinator.view = view
        state.editor.textView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? ClearlineTextView else { return }
        let wasHidden = scroll.isHidden
        let hidden = state.isMarkdownPreview || state.showReviews
        if hidden && view.window?.firstResponder === view {
            view.window?.makeFirstResponder(nil)
        }
        scroll.isHidden = hidden
        if wasHidden && !scroll.isHidden { view.window?.makeFirstResponder(view) }
        state.editor.textView = view
        let switching = state.editor.documentID != document.id || !context.coordinator.loaded
        if switching {
            context.coordinator.loaded = true
            context.coordinator.updating = true
            view.undoManager?.removeAllActions()
            view.isRichText = document.format == .rtf
            view.isEditable = true
            let body = RichContent.body(state.preferences.textSize)
            if view.isRichText {
                do {
                    let content = try document.richText.map { try RichContent.decode($0, expected: document.text) }
                    view.textStorage?.setAttributedString(content ?? NSAttributedString(string: document.text, attributes: body))
                } catch {
                    view.textStorage?.setAttributedString(NSAttributedString(string: document.text, attributes: body))
                    view.isEditable = false
                    DispatchQueue.main.async {
                        guard state.current?.id == document.id else { return }
                        state.error = error.localizedDescription + " This document is read-only. Use Recover Plain Text Copy in the workspace menu."
                    }
                }
            } else { view.string = document.text }
            view.setSelectedRange(NSRange(location: 0, length: 0))
            if view.isRichText {
                view.defaultParagraphStyle = body[.paragraphStyle] as? NSParagraphStyle
                view.typingAttributes = view.textStorage.flatMap { $0.length > 0 ? $0.attributes(at: 0, effectiveRange: nil) : nil } ?? body
            }
            state.editor.documentID = document.id
            context.coordinator.updating = false
            context.coordinator.refreshSelection()
            if document.text.isEmpty {
                DispatchQueue.main.async { [weak view] in
                    guard let view, state.current?.id == document.id, !state.isMarkdownPreview,
                          let window = view.window, window.attachedSheet == nil else { return }
                    window.makeFirstResponder(view)
                }
            }
        }
        if !view.hasMarkedText() {
            if !view.isRichText { view.font = NSFont.systemFont(ofSize: state.preferences.textSize); view.textColor = .labelColor }
            let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 9; paragraph.paragraphSpacing = 10
            if !view.isRichText { view.defaultParagraphStyle = paragraph; view.typingAttributes = [.font: NSFont.systemFont(ofSize: state.preferences.textSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph] }
            if !view.isRichText { view.textStorage?.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: view.string.utf16.count)) }
            if let layout = view.layoutManager {
                let full = NSRange(location: 0, length: view.string.utf16.count)
                layout.removeTemporaryAttribute(.underlineStyle, forCharacterRange: full)
                layout.removeTemporaryAttribute(.underlineColor, forCharacterRange: full)
                layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
                for issue in state.suggestions where issue.revision == document.revision && (try? EditEngine.validate(issue, in: document)) != nil {
                    let color: NSColor = issue.optional ? .systemOrange : .systemRed
                    layout.addTemporaryAttributes([.underlineStyle: NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue, .underlineColor: color], forCharacterRange: issue.range.nsRange)
                    if state.selectedIssue == issue.id { layout.addTemporaryAttribute(.backgroundColor, value: color.withAlphaComponent(0.1), forCharacterRange: issue.range.nsRange) }
                }
            }
        }
        if switching { view.updateTableWidth() }
        WorkspaceZoom.apply(state.workspaceZoom, to: scroll)
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        let state: AppState
        weak var view: NSTextView?
        var updating = false
        var loaded = false
        init(state: AppState) { self.state = state }
        func textDidChange(_ notification: Notification) {
            guard !updating, let view else { return }
            if view.hasMarkedText() { state.compositionBegan(); return }
            state.capture(view)
            (view as? ClearlineTextView)?.updateTableWidth()
            refreshSelection()
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !updating, let view else { return }
            (view as? ClearlineTextView)?.syncCellStyle()
            EditorBridge.syncListTypingStyle(in: view)
            refreshSelection()
        }
        func textViewDidChangeTypingAttributes(_ notification: Notification) { refreshSelection() }

        private var pendingSelection = false
        func refreshSelection() {
            guard !updating, !pendingSelection else { return }
            pendingSelection = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                pendingSelection = false
                guard let view, state.editor.textView === view, state.editor.documentID == state.current?.id else { return }
                let selection = view.selectedRange()
                if state.selection != selection { state.selection = selection }
                let style = view.isRichText ? EditorBridge.formatState(view) : RichFormatState()
                if state.formatState != style { state.formatState = style }
                let inTable = view.isRichText && view.textStorage.map { RichTable.block($0, at: selection.location) != nil } == true
                if state.inRichTable != inTable { state.inRichTable = inTable }
            }
        }

        func textView(_ view: NSTextView, shouldChangeTextInRanges ranges: [NSValue], replacementStrings strings: [String]?) -> Bool {
            guard view.isRichText, let strings, let storage = view.textStorage,
                  (view as? ClearlineTextView)?.editingStructure != true,
                  view.undoManager?.isUndoing != true, view.undoManager?.isRedoing != true else { return true }
            return ranges.count == strings.count && zip(ranges, strings).allSatisfy { item, replacement in
                RichTable.allowsTyping(in: storage, range: item.rangeValue, replacement: replacement) &&
                EditorBridge.permitsListTextChange(in: view, range: item.rangeValue, replacement: replacement)
            }
        }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard view.isRichText, view.isEditable, !view.hasMarkedText() else { return false }
            if (view as? ClearlineTextView)?.handleTableCommand(selector) == true { return true }
            return state.editor.handleListCommand(selector, in: view)
        }
    }
}

final class ClearlineTextView: NSTextView, NSPopoverDelegate {
    weak var state: AppState?
    var editingStructure = false
    private var contextSelection: NSRange?
    private var writingPopover: NSPopover?
    private var quickWritingSession: AISession?
    private var writingAnchor = NSRect.zero

    override func paste(_ sender: Any?) {
        guard isRichText else { super.paste(sender); return }
        let board = NSPasteboard.general
        if board.availableType(from: [.rtfd, .fileURL]) != nil {
            state?.error = "Attachments cannot be saved in RTF. Use Paste and Match Style to paste only the text."
            return
        }
        let location = selectedRange().location
        let structured = textStorage.map { storage in
            RichTable.block(storage, at: location) != nil || EditorBridge.listMarkerRange(in: storage, at: location) != nil
        } ?? false
        if let data = board.data(forType: .rtf) {
            do {
                let content = try RichContent.readRTF(data)
                try pasteRichContent(content)
            } catch { state?.error = error.localizedDescription }
        } else if structured {
            pasteAsPlainText(sender)
        } else if board.availableType(from: [.string, .html]) != nil {
            super.paste(sender)
        } else {
            state?.error = "Paste text or a table here. Images and attachments are unsupported."
        }
    }

    override func pasteAsPlainText(_ sender: Any?) {
        guard isRichText, let text = NSPasteboard.general.string(forType: .string) else {
            super.pasteAsPlainText(sender)
            return
        }
        insertText(RichTextConversion.normalizedLineEndings(text), replacementRange: selectedRange())
    }

    func pasteRichContent(_ content: NSAttributedString) throws {
        try RichContent.validate(content)
        guard let storage = textStorage, isEditable, !hasMarkedText() else { throw EditError.stale }
        let range = selectedRange()
        let value = NSMutableAttributedString(attributedString: content)
        if RichTable.block(storage, at: range.location) != nil ||
            EditorBridge.listMarkerRange(in: storage, at: range.location) != nil {
            guard !content.string.contains(where: \.isNewline),
                  let style = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) else {
                throw RichTextError.paste
            }
            value.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: value.length))
        } else if content.length > 0 {
            // A table or list needs its own paragraph on both sides of the paste.
            let source = storage.string as NSString
            let atStart = range.location == 0 || source.character(at: range.location - 1) == 10
            let atEnd = NSMaxRange(range) == storage.length || source.character(at: NSMaxRange(range)) == 10
            func structured(_ index: Int) -> Bool {
                guard let p = content.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle else { return false }
                return !p.textBlocks.isEmpty || !p.textLists.isEmpty
            }
            if !atStart && structured(0) { throw RichTable.TableError.location }
            if !atEnd && !content.string.hasSuffix("\n") && structured(content.length - 1) { throw RichTable.TableError.location }
        }
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: value.string) else { throw RichTextError.paste }
        storage.replaceCharacters(in: range, with: value)
        setSelectedRange(NSRange(location: range.location + value.length, length: 0))
        didChangeText()
        undoManager?.setActionName("Paste")
    }

    override func rightMouseDown(with event: NSEvent) {
        // AppKit can select the word under a right-click. Use the user's existing selection.
        contextSelection = selectedRange()
        defer { contextSelection = nil }
        super.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let selection = contextSelection ?? selectedRange()
        let menu = super.menu(for: event) ?? NSMenu()
        setSelectedRange(selection)
        let point = convert(event.locationInWindow, from: nil)
        writingAnchor = NSRect(x: point.x, y: point.y, width: 1, height: 1)
        addWritingItems(to: menu, selection: selection)
        return menu
    }

    static let quickEditTag = 1

    private var canOfferWriting: Bool {
        guard let state else { return false }
        return state.editor.documentID == state.current?.id && state.current?.text == string && !hasMarkedText() && !string.isEmpty
    }

    func addWritingItems(to menu: NSMenu, selection: NSRange) {
        guard let state, canOfferWriting else { return }
        let scope = selection.length > 0 ? "Selection" : "Document"
        func item(for action: WritingAction, title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(quickWrite(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = state.makeWritingSession(action, selection: selection)
            item.isEnabled = item.representedObject != nil
            return item
        }
        // Quick edit asks for instructions first and leaves the saved action alone.
        let quick = item(for: .custom, title: "Quick edit — \(scope)…")
        quick.tag = Self.quickEditTag
        quick.image = NSImage(systemSymbolName: "pencil.line", accessibilityDescription: nil)
        menu.insertItem(quick, at: 0)
        let saved = state.preferences.writingAction
        let primary = item(for: saved, title: "\(saved.rawValue) — \(scope)")
        primary.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        menu.insertItem(primary, at: 1)
        let submenu = NSMenu(title: "Writing actions")
        let actions = [saved] + WritingAction.allCases.filter { $0 != .voice && $0 != saved }
        for action in actions {
            let choice = item(for: action, title: action.rawValue)
            choice.state = action == saved ? .on : .off
            submenu.addItem(choice)
        }
        let parent = NSMenuItem(title: "Writing actions for \(scope.lowercased())", action: nil, keyEquivalent: "")
        parent.submenu = submenu
        menu.insertItem(parent, at: 2)
        menu.insertItem(.separator(), at: 3)
    }

    @objc private func quickWrite(_ sender: NSMenuItem) {
        guard let session = sender.representedObject as? AISession else { return }
        presentWriting(session, quickEdit: sender.tag == Self.quickEditTag)
    }

    /// Opens the quick edit prompt for the current selection, or the whole document without one.
    func quickEdit() {
        guard let state, canOfferWriting, window != nil,
              let session = state.makeWritingSession(.custom, selection: selectedRange()) else { NSSound.beep(); return }
        presentWriting(session, quickEdit: true)
    }

    private func presentWriting(_ session: AISession, quickEdit: Bool) {
        guard let state, state.current?.id == session.documentID, state.current?.revision == session.revision,
              state.current?.text == string, !hasMarkedText(), window != nil else { return }
        writingPopover?.close()
        if !quickEdit { state.setWritingAction(session.action, session: session) }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        let controller = NSHostingController(rootView: QuickWritingView(state: state, session: session, quickEdit: quickEdit, close: { [weak popover] in popover?.close() }))
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        writingPopover = popover
        quickWritingSession = session
        if quickEdit {
            popover.show(relativeTo: quickEditAnchor(for: selectedRange()), of: self, preferredEdge: .maxY)
        } else {
            popover.show(relativeTo: writingAnchor, of: self, preferredEdge: .maxX)
        }
        if session.action != .translate && session.action != .custom { session.run(state: state) }
    }

    /// The visible part of the selection, or the insertion point, so the prompt sits beside the text it changes.
    func quickEditAnchor(for range: NSRange) -> NSRect {
        var rect = NSRect.zero
        if let layoutManager, let textContainer {
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
                .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        }
        rect.size.width = max(rect.width, 1); rect.size.height = max(rect.height, 1)
        let visible = rect.intersection(visibleRect)
        return visible.isEmpty ? NSRect(x: visibleRect.midX, y: visibleRect.midY, width: 1, height: 1) : visible
    }

    func popoverDidClose(_ notification: Notification) {
        // Replacing one popover with another closes the old one after the new one is stored.
        guard notification.object as? NSPopover === writingPopover else { return }
        quickWritingSession?.cancel()
        quickWritingSession = nil
        writingPopover = nil
    }

    private var undoObservers: [NSObjectProtocol] = []
    private lazy var documentUndoManager: UndoManager = {
        let manager = UndoManager()
        // Storage-level edits undo their text without notifying the document delegate.
        // Publish the completed undo/redo so autosave follows what the editor displays.
        undoObservers = [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange].map { name in
            NotificationCenter.default.addObserver(forName: name, object: manager, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.didChangeText() }
            }
        }
        return manager
    }()
    deinit { undoObservers.forEach { NotificationCenter.default.removeObserver($0) } }
    override var undoManager: UndoManager? { documentUndoManager }
    override func unmarkText() {
        super.unmarkText()
        state?.capture(self)
        state?.compositionEnded()
    }
}
