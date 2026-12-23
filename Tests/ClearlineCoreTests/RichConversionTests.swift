import XCTest
import AppKit
@testable import ClearlineCore
@testable import ClearlineApp

final class RichConversionTests: XCTestCase {
    @MainActor
    func testMarkdownConversionPreservesEditableFormattingThroughRTF() throws {
        let source = """
        # Field Guide

        **Pack carefully** and *check* [weather](https://example.com).

        - one
          - nested
        - two

        3. three
        4. four

        | Time | |
        |---|---:|
        | 9:00 | **Start** |
        | | |
        """
        let result = RichTextConversion.markdown(source, textSize: 18)
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertEqual(result.content.string, "Field Guide\nPack carefully and check weather.\n\t•\tone\n\t•\tnested\n\t•\ttwo\n\t3.\tthree\n\t4.\tfour\nTime\n\n9:00\nStart\n\n\n")
        let saved = try RichContent.encode(result.content)
        let reopened = try RichContent.decode(saved, expected: result.content.string)
        XCTAssertEqual(Array(reopened.string.utf16), Array(result.content.string.utf16))
        let text = reopened.string as NSString
        let heading = try XCTUnwrap(reopened.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(heading.pointSize, 30)
        let bold = try XCTUnwrap(reopened.attribute(.font, at: text.range(of: "Pack").location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: bold).contains(.boldFontMask))
        let italic = try XCTUnwrap(reopened.attribute(.font, at: text.range(of: "check").location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: italic).contains(.italicFontMask))
        let link = reopened.attribute(.link, at: text.range(of: "weather").location, effectiveRange: nil)
        XCTAssertEqual((link as? URL)?.absoluteString ?? link as? String, "https://example.com")
        let nested = try XCTUnwrap(reopened.attribute(.paragraphStyle, at: text.range(of: "nested").location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(nested.textLists.count, 2)
        let number = try XCTUnwrap(reopened.attribute(.paragraphStyle, at: text.range(of: "three").location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(number.textLists.first?.startingItemNumber, 3)
        var cells = [String]()
        reopened.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: reopened.length)) { value, _, _ in
            guard let style = value as? NSParagraphStyle, let cell = style.textBlocks.first as? NSTextTableBlock else { return }
            cells.append("\(cell.startingRow):\(cell.startingColumn)")
            XCTAssertEqual(style.alignment, cell.startingColumn == 1 ? .right : .left)
        }
        XCTAssertEqual(cells, ["0:0", "0:1", "1:0", "1:1", "2:0", "2:1"])
    }

    @MainActor
    func testUnsupportedMarkupRetainedAndWarned() throws {
        let source = """
        # Heading

        Image ![a picture](image.png)

        [Relative link](somewhere)

        ---

        ```swift
        print("hello")

        print("there")
        ```

        | A | B |
        |---|---|
        | 1 | 2 | extra |

        **Still bold**
        """
        let result = RichTextConversion.markdown(source, textSize: 18)
        XCTAssertEqual(result.warnings.count, 5)
        XCTAssertTrue(result.content.string.hasPrefix("Heading\n"))
        XCTAssertTrue(result.content.string.contains("Image ![a picture](image.png)"))
        XCTAssertTrue(result.content.string.contains("[Relative link](somewhere)"))
        XCTAssertTrue(result.content.string.contains("\n---\n"))
        XCTAssertTrue(result.content.string.contains("```swift\nprint(\"hello\")\n\nprint(\"there\")\n```"))
        XCTAssertTrue(result.content.string.contains("| 1 | 2 | extra |"))
        XCTAssertTrue(result.content.string.hasSuffix("Still bold"))
        let bold = try XCTUnwrap(result.content.attribute(.font, at: (result.content.string as NSString).range(of: "Still bold").location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: bold).contains(.boldFontMask))
        _ = try RichContent.encode(result.content)
    }

    @MainActor
    func testPlainTextCopyLeavesMarkdownAndSourceRevisionUnchanged() throws {
        let state = AppState(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), autoload: false)
        state.ready = true
        let original = WritingDocument(title: "Notes", text: "# Title\n\n**literal**", format: .txt)
        state.library.documents = [original]
        state.library.selectedID = original.id
        state.recordRevision(original, force: true)
        let revisions = state.library.revisions
        state.makeRichTextCopy()
        let copy = try XCTUnwrap(state.current)
        XCTAssertEqual(copy.format, .rtf)
        XCTAssertEqual(copy.text, original.text)
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertEqual(state.library.documents.first(where: { $0.id == original.id }), original)
        XCTAssertEqual(state.library.revisions.map(\.id), revisions.map(\.id))
        XCTAssertEqual(try RichContent.decode(XCTUnwrap(copy.richText), expected: copy.text).string, original.text)
        let windowsText = RichTextConversion.plainText("**literal**\r\nnext", textSize: 18)
        XCTAssertEqual(windowsText.content.string, "**literal**\nnext")
        XCTAssertFalse(windowsText.warnings.isEmpty)
    }

    @MainActor
    func testExportFormatMatchesExtensionAndPayload() throws {
        let url = URL(fileURLWithPath: "/tmp/guide")
        XCTAssertThrowsError(try ExportFormat.rtf.destination(url))
        XCTAssertEqual(try ExportFormat.rtf.destination(url.appendingPathExtension("rtf")).pathExtension, "rtf")
        XCTAssertEqual(try ExportFormat.md.destination(url.appendingPathExtension("markdown")).pathExtension, "markdown")
        XCTAssertThrowsError(try ExportFormat.rtf.destination(url.appendingPathExtension("txt")))
        XCTAssertThrowsError(try ExportFormat.txt.destination(url.appendingPathExtension("unknown")))
        let state = AppState(autoload: false)
        let source = WritingDocument(text: "# Heading\n**literal**", format: .md)
        XCTAssertEqual(try state.exportData(source, as: .md), Data(source.text.utf8))
        let conversion = RichTextConversion.markdown(source.text, textSize: 18)
        var rich = WritingDocument(text: conversion.content.string, format: .rtf)
        rich.richText = try RichContent.encode(conversion.content)
        XCTAssertEqual(try state.exportData(rich, as: .rtf), rich.richText)
        XCTAssertEqual(try state.exportData(rich, as: .txt), Data(rich.text.utf8))
        XCTAssertThrowsError(try state.exportData(rich, as: .md))
        rich.text += " mismatch"
        XCTAssertThrowsError(try state.exportData(rich, as: .rtf))
    }
}
