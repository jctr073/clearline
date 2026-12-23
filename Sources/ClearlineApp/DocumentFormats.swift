import AppKit
import UniformTypeIdentifiers
import ClearlineCore

enum ExportFormat: String, CaseIterable {
    case rtf, docx, md, txt

    var title: String {
        switch self {
        case .rtf: return "Rich Text (.rtf)"
        case .docx: return "Word Document (.docx)"
        case .md: return "Markdown (.md)"
        case .txt: return "Plain Text (.txt)"
        }
    }

    var contentType: UTType {
        switch self {
        case .rtf: return .rtf
        case .docx: return UTType(filenameExtension: rawValue)!
        case .md: return UTType(filenameExtension: rawValue) ?? .plainText
        case .txt: return .plainText
        }
    }

    static func choices(for format: DocumentFormat) -> [ExportFormat] {
        switch format {
        case .rtf: return [.rtf, .docx, .txt]
        case .md: return [.md, .txt, .rtf, .docx]
        case .txt: return [.txt, .rtf, .docx]
        }
    }

    func destination(_ url: URL) throws -> URL {
        let suffix = url.pathExtension.lowercased()
        // Use the exact destination approved by NSSavePanel, including its
        // automatic extension and overwrite confirmation.
        guard suffix == rawValue || (self == .md && suffix == "markdown") else {
            throw FormatError.extensionMismatch
        }
        return url
    }
}

extension AppState {
    func importDocument() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [
            .plainText, ExportFormat.md.contentType, UTType(filenameExtension: "markdown") ?? .plainText,
            .rtf, ExportFormat.docx.contentType
        ]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= 20_000_000 else { throw FormatError.tooLarge }
            let ext = url.pathExtension.lowercased()
            let title = url.deletingPathExtension().lastPathComponent
            switch ext {
            case "rtf", "docx":
                guard confirmFileImport(ext) else { return }
                let attributed: NSAttributedString
                if ext == "rtf" { attributed = try RichContent.readRTF(data) }
                else { attributed = try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil) }
                let rich = try RichContent.encode(attributed)
                newDocument(text: attributed.string, title: title, format: .rtf, richText: rich)
            case "md", "markdown", "txt", "":
                guard let text = String(data: data, encoding: .utf8) else { throw FormatError.encoding }
                newDocument(text: text, title: title, format: ext == "md" || ext == "markdown" ? .md : .txt)
            default:
                throw FormatError.unsupported
            }
        } catch { self.error = error.localizedDescription }
    }

    func makeRichTextCopy() {
        guard let document = current, document.format != .rtf, tableSession == nil,
              editor.textView?.hasMarkedText() != true else { return }
        let result = document.format == .md
            ? RichTextConversion.markdown(document.text, textSize: preferences.textSize)
            : RichTextConversion.plainText(document.text, textSize: preferences.textSize)
        if !result.warnings.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Review changes to the rich text copy"
            let introduction = document.format == .md ? "Unsupported Markdown passages will remain literal in the new copy." : "Review changes to the new copy."
            alert.informativeText = introduction + "\n\n" +
                result.warnings.prefix(5).joined(separator: "\n") +
                (result.warnings.count > 5 ? "\nAnd \(result.warnings.count - 5) other passages." : "")
            alert.addButton(withTitle: "Make Copy")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            try createRichTextCopy(of: document, result: result)
        } catch { self.error = error.localizedDescription }
    }

    func createRichTextCopy(of document: WritingDocument, result: RichTextConversion.Result) throws {
        let data = try RichContent.encode(result.content)
        newDocument(text: result.content.string, title: document.title + " rich text copy", format: .rtf, richText: data)
    }

    func exportDocument() {
        guard let document = current, editor.textView?.hasMarkedText() != true, canLeaveEditor() else { return }
        let choices = ExportFormat.choices(for: document.format)
        let chooser = NSAlert()
        chooser.messageText = "Export document"
        chooser.informativeText = "Choose a file format for the exported copy."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26), pullsDown: false)
        popup.setAccessibilityLabel("Export format")
        popup.addItems(withTitles: choices.map(\.title))
        popup.selectItem(at: 0)
        chooser.accessoryView = popup
        chooser.addButton(withTitle: "Continue")
        chooser.addButton(withTitle: "Cancel")
        guard chooser.runModal() == .alertFirstButtonReturn, choices.indices.contains(popup.indexOfSelectedItem) else { return }
        let format = choices[popup.indexOfSelectedItem]
        guard confirmFileExport(document, as: format) else { return }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = document.title + "." + format.rawValue
        panel.allowedContentTypes = [format.contentType]
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let destination = try format.destination(url)
            let data = try exportData(document, as: format)
            try data.write(to: destination, options: .atomic)
        } catch { self.error = error.localizedDescription }
    }

    func exportData(_ document: WritingDocument, as format: ExportFormat) throws -> Data {
        guard ExportFormat.choices(for: document.format).contains(format) else { throw FormatError.unsupported }
        switch format {
        case .md, .txt:
            return Data(document.text.utf8)
        case .rtf, .docx:
            let attributed: NSAttributedString
            if let rich = document.richText, document.format == .rtf {
                attributed = try RichContent.decode(rich, expected: document.text)
                if format == .rtf { return rich }
            } else {
                attributed = RichTextConversion.plainText(document.text, textSize: preferences.textSize).content
            }
            if format == .rtf { return try RichContent.encode(attributed) }
            return try attributed.data(from: NSRange(location: 0, length: attributed.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
        }
    }

    private func confirmFileImport(_ ext: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Import \(ext.uppercased())?"
        alert.informativeText = ext == "docx"
            ? "The macOS Word converter may lose formatting, list and table structure, comments, tracked changes and layout. Import creates a library copy. Keep the original file."
            : "Clearline supports editable text, formatting, lists and tables in RTF. Advanced layout and attachments are outside its supported formats. Import creates a library copy. Keep the original file."
        alert.addButton(withTitle: "Import Copy")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func confirmFileExport(_ document: WritingDocument, as format: ExportFormat) -> Bool {
        var warning: String
        if format == .docx {
            warning = "The macOS Word converter may change text or lose formatting, list and table structure."
        } else if document.format == .rtf && format == .txt {
            warning = "Plain text export removes all formatting and editable list and table structure."
        } else if document.format == .md && format == .rtf {
            warning = "This export contains literal Markdown source. Use Make Rich Text Copy to convert supported Markdown formatting."
        } else if format == .rtf && document.format != .rtf && RichTextConversion.normalizedLineEndings(document.text) != document.text {
            warning = ""
        } else {
            return true
        }
        if [.rtf, .docx].contains(format), document.format != .rtf, RichTextConversion.normalizedLineEndings(document.text) != document.text {
            if !warning.isEmpty { warning += " " }
            warning += "Windows or older Mac line endings will become standard line breaks."
        }
        let alert = NSAlert()
        alert.messageText = "Export as \(format.title)?"
        alert.informativeText = warning
        alert.addButton(withTitle: "Export")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

enum FormatError: String, Error, LocalizedError {
    case tooLarge = "This file exceeds the 20 MB import limit."
    case encoding = "This file is not UTF-8 text. Convert its encoding before importing."
    case unsupported = "This file format is not supported."
    case extensionMismatch = "The filename extension must match the selected export format."
    var errorDescription: String? { rawValue }
}
