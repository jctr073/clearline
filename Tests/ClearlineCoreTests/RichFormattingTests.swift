import XCTest
import AppKit
@testable import ClearlineCore
@testable import ClearlineApp

final class RichFormattingTests: XCTestCase {
    @MainActor
    private func fixture(_ string: String) -> (ClearlineTextView, EditorBridge, WritingDocument) {
        let view = ClearlineTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.isRichText = true
        view.allowsUndo = true
        let attributes = RichContent.body(18)
        view.textStorage?.setAttributedString(NSAttributedString(string: string, attributes: attributes))
        view.typingAttributes = attributes
        let document = WritingDocument(text: string, format: .rtf)
        let bridge = EditorBridge()
        bridge.textView = view
        bridge.documentID = document.id
        return (view, bridge, document)
    }

    @MainActor
    func testMixedSelectionTogglesTogetherAndUndoRestoresStyles() throws {
        let (view, bridge, document) = fixture("Bold plain")
        let storage = try XCTUnwrap(view.textStorage)
        storage.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 18), range: NSRange(location: 0, length: 4))
        view.setSelectedRange(NSRange(location: 0, length: storage.length))
        XCTAssertNil(EditorBridge.formatState(view).bold)
        bridge.richFormat(.bold, document: document)
        XCTAssertEqual(EditorBridge.formatState(view).bold, true)
        view.undoManager?.undo()
        XCTAssertNil(EditorBridge.formatState(view).bold)
        view.undoManager?.redo()
        XCTAssertEqual(EditorBridge.formatState(view).bold, true)
    }

    @MainActor
    func testCaretFormattingAppliesToSubsequentTyping() throws {
        let (view, bridge, document) = fixture("")
        bridge.richFormat(.bold, document: document)
        bridge.richFormat(.underline, document: document)
        XCTAssertEqual(EditorBridge.formatState(view).bold, true)
        XCTAssertEqual(EditorBridge.formatState(view).underline, true)
        view.insertText("A", replacementRange: view.selectedRange())
        let storage = try XCTUnwrap(view.textStorage)
        let font = try XCTUnwrap(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: font).contains(.boldFontMask))
        XCTAssertEqual(storage.attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int, NSUnderlineStyle.single.rawValue)
    }

    @MainActor
    func testParagraphFormattingIncludesEveryTouchedParagraphAndPreservesTable() throws {
        let (view, bridge, document) = fixture("A\nB\nC")
        let storage = try XCTUnwrap(view.textStorage)
        let table = NSTextTable(); table.numberOfColumns = 1
        let block = NSTextTableBlock(table: table, startingRow: 0, rowSpan: 1, startingColumn: 0, columnSpan: 1)
        let style = NSMutableParagraphStyle(); style.textBlocks = [block]
        storage.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 2, length: 2))
        view.setSelectedRange(NSRange(location: 0, length: 3))
        bridge.richFormat(.spacing(.spacingAfter, 12), document: document)
        let first = try XCTUnwrap(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let cell = try XCTUnwrap(storage.attribute(.paragraphStyle, at: 2, effectiveRange: nil) as? NSParagraphStyle)
        let last = try XCTUnwrap(storage.attribute(.paragraphStyle, at: 4, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(first.paragraphSpacing, 12)
        XCTAssertEqual(cell.paragraphSpacing, 12)
        XCTAssertEqual(last.paragraphSpacing, 8)
        XCTAssertTrue(cell.textBlocks.first === block)
        bridge.richFormat(.clear, document: document)
        XCTAssertTrue((storage.attribute(.paragraphStyle, at: 2, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.first === block)
        bridge.richFormat(.bullet, document: document)
        XCTAssertEqual(view.string, "A\nB\nC")
    }

    @MainActor
    func testNumberedListShowsMarkersAndRoundTripsExactly() throws {
        let (view, bridge, document) = fixture("One\nTwo\nThree 😀")
        view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count))
        bridge.richFormat(.number, document: document)
        let expected = "\t1.\tOne\n\t2.\tTwo\n\t3.\tThree 😀"
        XCTAssertEqual(view.string, expected)
        let storage = try XCTUnwrap(view.textStorage)
        XCTAssertEqual(EditorBridge.listMarkerRange(in: storage, at: 0), NSRange(location: 0, length: 4))
        XCTAssertFalse(EditorBridge.permitsListTextChange(in: view, range: NSRange(location: 0, length: 1), replacement: ""))
        XCTAssertTrue(EditorBridge.permitsListTextChange(in: view, range: NSRange(location: 4, length: 3), replacement: "First"))
        let data = try RichContent.encode(storage)
        let restored = try RichContent.decode(data, expected: expected)
        XCTAssertEqual(restored.string, expected)
        let paragraph = try XCTUnwrap(restored.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(paragraph.textLists.first?.marker(forItemNumber: 2), "2.")
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        layout.ensureLayout(for: container)
        let marker = layout.glyphRange(forCharacterRange: NSRange(location: 1, length: 2), actualCharacterRange: nil)
        XCTAssertGreaterThan(layout.boundingRect(forGlyphRange: marker, in: container).width, 0)
        view.undoManager?.undo()
        XCTAssertEqual(view.string, document.text)
        view.undoManager?.redo()
        XCTAssertEqual(view.string, expected)
    }

    @MainActor
    func testReturnContinuesAndExitsListAndTabChangesLevel() throws {
        let (view, bridge, document) = fixture("One\nTwo")
        view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count))
        bridge.richFormat(.number, document: document)
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        XCTAssertTrue(bridge.handleListCommand(#selector(NSResponder.insertTab(_:)), in: view))
        XCTAssertEqual(view.string, "\t1.\tOne\n\t1.\tTwo")
        let storage = try XCTUnwrap(view.textStorage)
        let nested = try XCTUnwrap(storage.attribute(.paragraphStyle, at: storage.length - 1, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(nested.textLists.count, 2)
        _ = try RichContent.encode(storage)
        XCTAssertTrue(bridge.handleListCommand(#selector(NSResponder.insertBacktab(_:)), in: view))
        XCTAssertEqual(view.string, "\t1.\tOne\n\t2.\tTwo")
        XCTAssertTrue(bridge.handleListCommand(#selector(NSResponder.insertNewline(_:)), in: view))
        XCTAssertEqual(view.string, "\t1.\tOne\n\t2.\tTwo\n\t3.\t")
        XCTAssertTrue(bridge.handleListCommand(#selector(NSResponder.insertNewline(_:)), in: view))
        XCTAssertEqual(view.string, "\t1.\tOne\n\t2.\tTwo\n")
        XCTAssertEqual(EditorBridge.formatState(view).list, "none")
        view.insertText("Outside", replacementRange: view.selectedRange())
        XCTAssertEqual(view.string, "\t1.\tOne\n\t2.\tTwo\nOutside")
        _ = try RichContent.encode(storage)
    }

    @MainActor
    func testBulletMarkerAndNumberedItemDeletionRenumber() throws {
        let (view, bridge, document) = fixture("One\nTwo\nThree")
        view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count))
        bridge.richFormat(.bullet, document: document)
        XCTAssertEqual(view.string, "\t•\tOne\n\t•\tTwo\n\t•\tThree")
        view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count))
        bridge.richFormat(.number, document: document)
        let second = (view.string as NSString).range(of: "\t2.\tTwo\n")
        view.setSelectedRange(second)
        XCTAssertTrue(bridge.handleListCommand(#selector(NSResponder.deleteBackward(_:)), in: view))
        XCTAssertEqual(view.string, "\t1.\tOne\n\t2.\tThree")
        _ = try RichContent.encode(try XCTUnwrap(view.textStorage))
    }
}
