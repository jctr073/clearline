import XCTest
import AppKit
import SwiftUI
@testable import ClearlineCore
@testable import ClearlineApp

final class RichDocumentTests: XCTestCase {
    @MainActor
    func testNativeStructureSurvivesRevisions() async throws {
        let view = ClearlineTextView()
        view.isRichText = true
        let content = try XCTUnwrap(view.textStorage)
        content.append(NSAttributedString(string: "Guide 😀\n", attributes: [.font: NSFont.boldSystemFont(ofSize: 21), .link: URL(string: "https://example.org")!]))
        for format in [NSTextList.MarkerFormat.disc, .decimal] {
            let style = NSMutableParagraphStyle()
            let list = NSTextList(markerFormat: format, options: 0)
            style.textLists = [list]
            content.append(NSAttributedString(string: "\t\(list.marker(forItemNumber: 1))\tTask\n", attributes: [.paragraphStyle: style]))
        }
        let start = content.length
        let table = NSTextTable()
        table.numberOfColumns = 2
        for (i, text) in ["Owner", "Due", "Jam", "", "", ""].enumerated() {
            let style = NSMutableParagraphStyle()
            style.textBlocks = [NSTextTableBlock(table: table, startingRow: i/2, rowSpan: 1, startingColumn: i%2, columnSpan: 1)]
            style.alignment = i%2 == 0 ? .left : .right
            content.append(NSAttributedString(string: text + "\n", attributes: [.paragraphStyle: style]))
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DocumentStore(directory: directory)
        var library = Library()
        var doc = WritingDocument(text: content.string, format: .rtf)
        doc.richText = try RichContent.encode(content)
        library.revisions = [Revision(document: doc)]
        for letter in ["i", "e"] {
            let range = (content.string as NSString).range(of: "Jam")
            let index = NSMaxRange(range) + doc.revision
            content.replaceCharacters(in: NSRange(location: index, length: 0), with: letter)
            doc.update(text: content.string, richText: try RichContent.encode(content))
            library.documents = [doc]
            try await store.save(library)
            library = try await store.load().0
            let saved = try XCTUnwrap(library.documents.first)
            content.setAttributedString(try RichContent.decode(XCTUnwrap(saved.richText), expected: saved.text))
            XCTAssertTrue(content.string.utf16.elementsEqual(doc.text.utf16))
            XCTAssertNotNil(content.attribute(.link, at: 0, effectiveRange: nil))
            let font = try XCTUnwrap(content.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            XCTAssertTrue(NSFontManager.shared.traits(of: font).contains(.boldFontMask))
            var cells = 0, lists = 0
            content.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: content.length)) { value, range, _ in
                guard let style = value as? NSParagraphStyle else { return }
                if !style.textLists.isEmpty { lists += 1 }
                if let block = style.textBlocks.first as? NSTextTableBlock {
                    XCTAssertGreaterThanOrEqual(range.location, start)
                    XCTAssertEqual(block.startingRow*2 + block.startingColumn, cells)
                    XCTAssertEqual(style.alignment, cells%2 == 0 ? .left : .right)
                    cells += 1
                }
            }
            XCTAssertEqual(cells, 6)
            XCTAssertEqual(lists, 2)
        }
        XCTAssertTrue(content.string.contains("Jamie"))
        let prior = try XCTUnwrap(library.revisions.first?.document)
        let restored = try RichContent.decode(XCTUnwrap(prior.richText), expected: prior.text)
        XCTAssertTrue(restored.string.hasSuffix("Jam\n\n\n\n"))
    }

    @MainActor
    private func fixture(_ initial: String = "") -> (AppState, ClearlineTextView, NativeEditor.Coordinator) {
        let state = AppState(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), autoload: false)
        let doc = WritingDocument(text: initial, format: .rtf)
        state.library.documents = [doc]
        state.library.selectedID = doc.id
        state.paused = true
        let view = ClearlineTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        view.isRichText = true
        view.allowsUndo = true
        view.state = state
        view.textStorage?.setAttributedString(NSAttributedString(string: initial, attributes: RichContent.body(18)))
        view.typingAttributes = RichContent.body(18)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        state.editor.textView = view
        state.editor.documentID = doc.id
        let coordinator = NativeEditor.Coordinator(state: state)
        coordinator.view = view
        view.delegate = coordinator
        return (state, view, coordinator)
    }

    @MainActor
    func testTableEditingAndUndo() throws {
        let (state, view, coordinator) = fixture("Before\nAfter")
        defer { withExtendedLifetime(coordinator) {} }
        let text = try XCTUnwrap(view.textStorage)
        let start = NSRange(location: 7, length: 0)
        view.setSelectedRange(start)
        let cells = try MarkdownTable.spreadsheetCells("Owner\tA|B\nJamie\t\n\t", firstRowIsHeader: true)
        try state.insertRichTable(cells, in: XCTUnwrap(state.current), at: start)
        let original = "Before\nOwner\nA|B\nJamie\n\n\n\nAfter"
        XCTAssertEqual(view.string, original)
        XCTAssertEqual(state.current?.text, original, state.error ?? "")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "Before\nAfter")
        view.undoManager?.redo()
        XCTAssertEqual(view.string, original)
        view.setSelectedRange(start)
        XCTAssertTrue(view.handleTableCommand(#selector(NSResponder.insertTab(_:))))
        XCTAssertEqual(view.selectedRange().location, 13)
        XCTAssertTrue(view.handleTableCommand(#selector(NSResponder.insertBacktab(_:))))
        XCTAssertEqual(view.selectedRange(), start)
        XCTAssertFalse(view.shouldChangeText(in: NSRange(location: 12, length: 1), replacementString: ""))
        XCTAssertFalse(view.shouldChangeText(in: NSRange(location: 6, length: 1), replacementString: ""))
        XCTAssertFalse(view.shouldChangeText(in: start, replacementString: "A\nB"))
        let blank = NSRange(location: 23, length: 0)
        view.setSelectedRange(blank)
        view.insertText("Tue", replacementRange: blank)
        XCTAssertTrue(view.string.contains("Jamie\nTue\n"))
        XCTAssertEqual(RichTable.block(text, at: 23)?.startingColumn, 1)
        state.editor.format(.spacing(.spacingAfter, 12), document: try XCTUnwrap(state.current))
        state.richTable(.right)
        state.richTable(.columnBefore)
        XCTAssertNil(state.error)
        XCTAssertTrue(view.string.contains("Jamie\n\nTue\n"))
        state.richTable(.deleteColumn)
        state.richTable(.rowAbove)
        state.richTable(.deleteRow)
        XCTAssertEqual(view.string, original.replacingOccurrences(of: "Jamie\n", with: "Jamie\nTue"))
        let document = try XCTUnwrap(state.current)
        let restored = try RichContent.decode(XCTUnwrap(document.richText), expected: view.string)
        XCTAssertEqual(try RichTable(in: restored, selection: start, size: 18).rows.count, 3)
        XCTAssertEqual((restored.attribute(.paragraphStyle, at: 23, effectiveRange: nil) as? NSParagraphStyle)?.alignment, .right)
        XCTAssertEqual((restored.attribute(.paragraphStyle, at: 23, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing, 12)
        state.richTable(.exit)
        XCTAssertNil(RichTable.block(text, at: view.selectedRange().location))
        let snapshot = Revision(document: document)
        try state.editor.replaceAll("new", action: "Change")
        // A later menu action runs in its own AppKit event group.
        if let manager = view.undoManager, manager.groupingLevel == 1 { manager.endUndoGrouping() }
        state.restore(snapshot)
        XCTAssertEqual(view.string, document.text)
        XCTAssertNotNil(RichTable.block(text, at: 7))
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "new")
    }

    @MainActor
    func testEmptyTableAndFinalParagraph() throws {
        let (state, view, coordinator) = fixture()
        defer { withExtendedLifetime(coordinator) {} }
        let text = try XCTUnwrap(view.textStorage)
        try state.insertRichTable([["", ""], ["", ""]], in: XCTUnwrap(state.current), at: view.selectedRange())
        XCTAssertEqual(text.string, "\n\n\n\n")
        view.insertText("Header", replacementRange: view.selectedRange())
        XCTAssertNotNil(RichTable.block(text, at: 0))
        view.setSelectedRange(NSRange(location: text.length - 1, length: 0))
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(text.string, "Header\n\n\n\n\n\n")
        XCTAssertEqual(view.selectedRange().location, text.length - 2)
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.selectedRange().location, text.length)
        view.insertText("After", replacementRange: view.selectedRange())
        XCTAssertNil(RichTable.block(text, at: text.length - 1))
        XCTAssertEqual(state.current?.text, text.string)
        XCTAssertNil(state.error)
    }

    @MainActor
    func testCorrectionsAndProposalSafety() throws {
        let (state, view, coordinator) = fixture("Bad spelling")
        defer { withExtendedLifetime(coordinator) {} }
        view.setSelectedRange(NSRange(location: 0, length: 3))
        state.editor.format(.bold, document: try XCTUnwrap(state.current))
        let doc = try XCTUnwrap(state.current)
        XCTAssertEqual(doc.revision, 1)
        let session = try XCTUnwrap(state.makeWritingSession(.clarity, selection: view.selectedRange(), wholeDocument: true))
        session.result = try OpenAIWire.parseResult(Data(#"{"text":"Different","explanation":"Fixture","tone":"","warnings":[],"recommendations":[],"edits":[]}"#.utf8))
        XCTAssertTrue(session.unsafeReplacement(in: state))
        session.apply(state: state)
        XCTAssertFalse(session.applied)
        XCTAssertEqual(view.string, doc.text)
        let issue = Suggestion(revision: doc.revision, category: .spelling, rule: "local.test", original: "Bad", replacement: "Good", explanation: "Fix", range: UTF16Range(0, 3))
        state.accept(issue)
        XCTAssertEqual(view.string, "Good spelling")
        let font = try XCTUnwrap(view.textStorage?.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: font).contains(.boldFontMask))
        view.undoManager?.undo()
        XCTAssertEqual(view.string, doc.text)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        try state.insertRichTable([["Yes", "Yes"]], in: XCTUnwrap(state.current), at: view.selectedRange())
        let grid = try XCTUnwrap(state.current)
        let cross = Suggestion(revision: grid.revision, category: .repetition, rule: "local.test", original: "Yes\nYes", replacement: "Yes", explanation: "Fix", range: UTF16Range(0, 7))
        XCTAssertTrue(state.editor.safeSuggestions([cross], in: grid).isEmpty)
        XCTAssertThrowsError(try state.editor.apply([cross], document: grid))
        XCTAssertEqual(view.string, grid.text)
    }

    @MainActor
    func testFailurePreservesSavedPairAndBlocksSwitch() throws {
        let (state, view, coordinator) = fixture("Good")
        defer { withExtendedLifetime(coordinator) {} }
        state.capture(view)
        let original = try XCTUnwrap(state.current)
        XCTAssertThrowsError(try RichContent.decode(XCTUnwrap(original.richText), expected: "Other"))
        view.textStorage?.append(NSAttributedString(string: "\u{0000}lost"))
        state.capture(view)
        XCTAssertEqual(state.current, original)
        state.select(UUID())
        XCTAssertEqual(state.current, original)
        XCTAssertEqual(state.saveStatus, "Save failed")
        view.textStorage?.setAttributedString(NSAttributedString(string: "Fixed"))
        state.capture(view)
        XCTAssertEqual(state.current?.text, "Fixed")
    }

    @MainActor
    func testStartNumberedListInEmptyEditor() throws {
        let (state, view, coordinator) = fixture()
        defer { withExtendedLifetime(coordinator) {} }
        state.editor.format(.number, document: try XCTUnwrap(state.current))
        view.insertText("One", replacementRange: view.selectedRange())
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        view.insertText("Two", replacementRange: view.selectedRange())
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        view.insertText("End", replacementRange: view.selectedRange())
        let doc = try XCTUnwrap(state.current)
        XCTAssertEqual(doc.text, "\t1.\tOne\n\t2.\tTwo\nEnd")
        let restored = try RichContent.decode(XCTUnwrap(doc.richText), expected: doc.text)
        XCTAssertNil(EditorBridge.listMarkerRange(in: restored, at: restored.length - 1))
        XCTAssertNil(state.error)
    }

    @MainActor
    func testPasteIntoCellAndAppendAfterList() throws {
        let (state, view, coordinator) = fixture()
        defer { withExtendedLifetime(coordinator) {} }
        try state.insertRichTable([["A"], [""]], in: XCTUnwrap(state.current), at: view.selectedRange())
        view.setSelectedRange(NSRange(location: 2, length: 0))
        try view.pasteRichContent(NSAttributedString(string: "One", attributes: [.font: NSFont.boldSystemFont(ofSize: 17)]))
        let storage = try XCTUnwrap(view.textStorage)
        XCTAssertEqual(RichTable.block(storage, at: 2)?.startingRow, 1)
        XCTAssertThrowsError(try view.pasteRichContent(NSAttributedString(string: "Two\nThree")))
        XCTAssertEqual(view.string, "A\nOne\n")
        state.richTable(.exit)
        view.insertText("Task", replacementRange: view.selectedRange())
        state.editor.format(.bullet, document: try XCTUnwrap(state.current))
        let doc = try XCTUnwrap(state.current)
        XCTAssertTrue(doc.text.contains("•"))
        let append = Suggestion(revision: doc.revision, category: .clarity, rule: "openai.append", original: "", replacement: "\n\nEnd", explanation: "", range: UTF16Range(storage.length, 0))
        try state.editor.apply([append], document: doc)
        XCTAssertEqual(state.current?.text, doc.text + "\n\nEnd")
        XCTAssertTrue((storage.attribute(.paragraphStyle, at: storage.length - 1, effectiveRange: nil) as? NSParagraphStyle)?.textLists.isEmpty == true)
        XCTAssertNil(state.error)
    }

    @MainActor
    func testRichWorkspaceSwitchingZoomAndStorage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = AppState(directory: directory, autoload: false)
        state.showOnboarding = false
        state.ready = true
        state.paused = true
        state.newDocument(title: "Field guide launch")
        XCTAssertEqual(state.current?.format, .rtf)
        let host = NSHostingView(rootView: WorkspaceView(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1230, height: 830), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        host.frame = window.contentView!.bounds
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        func display() { RunLoop.current.run(until: Date().addingTimeInterval(0.15)); host.layoutSubtreeIfNeeded() }
        display()
        let view = try XCTUnwrap(state.editor.textView as? ClearlineTextView)
        XCTAssertTrue(view.isRichText)
        window.makeFirstResponder(view)
        let source = """
        Please send final edits by **Wednesday** so we have time for review.

        ### Before we publish

        - Confirm the photo credits with Jamie.
        - Test the links in the welcome email.

        | Task | Owner | Due |
        |---|---|---:|
        | Review the draft | Jamie | Tue |
        | Send invitations | Alex | Wed |
        | Publish the guide | Sam | Fri |

        We’ll meet at *10 am on Friday* for a final read.
        """
        let content = RichTextConversion.markdown(source, textSize: 18).content
        try view.pasteRichContent(content)
        let saved = try XCTUnwrap(state.current)
        XCTAssertEqual(saved.text, content.string)
        XCTAssertNotNil(saved.richText)
        state.newDocument(text: "# Title", title: "Source", format: .md)
        display()
        XCTAssertFalse(view.isRichText)
        XCTAssertEqual(view.string, "# Title")
        state.select(saved.id)
        display()
        XCTAssertTrue(view.isRichText)
        XCTAssertEqual(view.string, saved.text)
        view.setSelectedRange((view.string as NSString).range(of: "Wednesday"))
        display()
        XCTAssertEqual(state.formatState.bold, true)
        let scroll = try XCTUnwrap(view.enclosingScrollView as? WorkspaceScrollView)
        XCTAssertGreaterThan(scroll.minimumDocumentWidth, 0)
        for (width, zoom) in [(1230.0, 1.0), (960.0, 2.0), (960.0, 0.5)] {
            window.setContentSize(NSSize(width: width, height: 830))
            window.appearance = NSAppearance(named: zoom == 0.5 ? .darkAqua : .aqua)
            state.setWorkspaceZoom(zoom)
            display()
            XCTAssertEqual(scroll.magnification, zoom, accuracy: 0.02)
            XCTAssertEqual(state.current?.richText, saved.richText)
            if let path = ProcessInfo.processInfo.environment["CLEARLINE_RICH_SNAPSHOTS"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path + "/rich-\(zoom).png"))
            }
        }
        XCTAssertNil(state.error)
    }

    @MainActor
    func testRichCaptureTiming() throws {
        let text = String(repeating: "Clear writing gives every reader more time to think deeply. ", count: 1000)
        let (state, view, coordinator) = fixture(text)
        defer { withExtendedLifetime(coordinator) {} }
        let grid = Array(repeating: Array(repeating: "Cell", count: 20), count: 5)
        try state.insertRichTable(grid, in: XCTUnwrap(state.current), at: view.selectedRange())
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<10 {
            view.insertText("x", replacementRange: NSRange(location: view.string.utf16.count, length: 0))
        }
        let ms = (ProcessInfo.processInfo.systemUptime - start) * 100
        print("Rich editor mean insert and capture with 10,000 words and 100 cells \(ms) ms")
        XCTAssertEqual(state.current?.text, view.string)
        XCTAssertTrue(view.string.hasSuffix("xxxxxxxxxx"))
        XCTAssertNil(state.error)
    }
}
