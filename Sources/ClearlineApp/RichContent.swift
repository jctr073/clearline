import AppKit
import ClearlineCore

enum RichTextError: String, LocalizedError {
    case mismatch = "The formatted content does not match the saved text. The original data has been preserved."
    case attachment = "This document contains an attachment. Clearline can only save text and formatting."
    case failed = "Clearline couldn’t save the formatting. Undo the last change or copy your work before closing."
    case paste = "Paste a single line within a list item or table cell, or move the cursor to a regular paragraph."
    case structure = "Copy the proposal or select a smaller passage within one style, list item or table cell."
    var errorDescription: String? { rawValue }
}

@MainActor
enum RichContent {
    static func validate(_ value: NSAttributedString) throws {
        if value.containsAttachments { throw RichTextError.attachment }
    }

    static func encode(_ value: NSAttributedString) throws -> Data {
        try validate(value)
        let data = try value.data(from: NSRange(location: 0, length: value.length),
                                  documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        // RTF normalizes some paragraph separators and can truncate at a NUL.
        // Never publish incompatible ranges to the library or the writing assistant.
        _ = try decode(data, expected: value.string)
        return data
    }

    static func readRTF(_ data: Data) throws -> NSAttributedString {
        var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: NSAttributedString.DocumentType.rtf]
        // TextKit 1 expects list markers to occupy real character ranges.
        if #available(macOS 15, *) { options[.textKit1ListMarkerFormatDocumentOption] = true }
        let result = try NSAttributedString(data: data, options: options, documentAttributes: nil)
        try validate(result)
        return result
    }

    static func decode(_ data: Data, expected: String) throws -> NSAttributedString {
        let result = try readRTF(data)
        if result.string.utf16.elementsEqual(expected.utf16) { return result }
        // Pre-existing documents may have list metadata without literal markers.
        guard let legacy = NSAttributedString(rtf: data, documentAttributes: nil),
              legacy.string.utf16.elementsEqual(expected.utf16) else { throw RichTextError.mismatch }
        try validate(legacy)
        return legacy
    }

    static func body(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        paragraph.paragraphSpacing = 8
        return [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    }
}


extension AppState {
    func recoverPlainCopy() {
        guard let doc = current, doc.format == .rtf else { return }
        newDocument(text: doc.text, title: doc.title + " recovered", format: .txt)
    }
}

extension EditorBridge {
    func safeSuggestions(_ candidates: [Suggestion], in document: WritingDocument) -> [Suggestion] {
        EditEngine.resolve(candidates.filter { permits($0, in: document) }, in: document)
    }

    func permits(_ edit: Suggestion, in document: WritingDocument) -> Bool {
        guard document.format == .rtf else { return true }
        return permitsReplacement(edit.range.nsRange, with: edit.replacement, in: document,
                                  appending: edit.rule == "openai.append")
    }

    func permitsReplacement(_ range: NSRange, with replacement: String, in document: WritingDocument, appending: Bool = false) -> Bool {
        guard documentID == document.id, let view = textView, view.isEditable,
              let storage = view.textStorage, range.location >= 0, range.length >= 0,
              range.location <= storage.length, range.length <= storage.length - range.location else { return false }
        if appending { return range.length == 0 && range.location == storage.length }
        guard RichTable.allowsTyping(in: storage, range: range, replacement: replacement),
              Self.permitsListTextChange(in: view, range: range, replacement: replacement) else { return false }
        // Only a uniform attributed range can safely inherit a single set of styles.
        guard range.length > 0 else { return true }
        var uniform = NSRange()
        _ = storage.attributes(at: range.location, longestEffectiveRange: &uniform, in: range)
        return uniform == range
    }
}
