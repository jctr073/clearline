import AppKit
import ClearlineCore

enum RichCommand: Hashable {
    enum Metric { case firstLineIndent, paragraphIndent, lineSpacing, spacingBefore, spacingAfter }
    case bold, italic, underline, strikethrough, clear, link
    case body, heading1, heading2, heading3, font(String), size(Double)
    case bullet, number, indent, outdent, left, center, right, justify
    case spacing(Metric, Double)
}

struct RichFormatState: Equatable {
    var bold: Bool? = false
    var italic: Bool? = false
    var underline: Bool? = false
    var strikethrough: Bool? = false
    var linked: Bool? = false
    var fontFamily: String? = NSFont.systemFont(ofSize: 18).familyName
    var fontSize: CGFloat? = 18
    var heading: String? = "body"
    var alignment: NSTextAlignment? = .left
    var list: String? = "none"
    var firstLineIndent: CGFloat? = 0
    var paragraphIndent: CGFloat? = 0
    var lineSpacing: CGFloat? = 0
    var spacingBefore: CGFloat? = 0
    var spacingAfter: CGFloat? = 0
    var inTable = false
}

/// Native TextKit 1 lists store the marker in the text, surrounded by tabs.
/// NSTextList supplies the semantic marker and RTF encodes it as list metadata.
@MainActor
extension EditorBridge {
    private static let decimalMarker = NSTextList.MarkerFormat(rawValue: "{decimal}.")

    static func formatState(_ view: NSTextView) -> RichFormatState {
        guard let storage = view.textStorage else { return RichFormatState() }
        let selection = view.selectedRange()
        var states: [RichFormatState] = []
        if selection.length > 0, NSMaxRange(selection) <= storage.length {
            storage.enumerateAttributes(in: selection) { attributes, _, _ in states.append(formatState(attributes)) }
        } else {
            states = [formatState(view.typingAttributes)]
        }
        guard var result = states.first else { return RichFormatState() }
        for state in states.dropFirst() {
            if result.bold != state.bold { result.bold = nil }
            if result.italic != state.italic { result.italic = nil }
            if result.underline != state.underline { result.underline = nil }
            if result.strikethrough != state.strikethrough { result.strikethrough = nil }
            if result.linked != state.linked { result.linked = nil }
            if result.fontFamily != state.fontFamily { result.fontFamily = nil }
            if result.fontSize != state.fontSize { result.fontSize = nil }
            if result.heading != state.heading { result.heading = nil }
            if result.alignment != state.alignment { result.alignment = nil }
            if result.list != state.list { result.list = nil }
            if result.firstLineIndent != state.firstLineIndent { result.firstLineIndent = nil }
            if result.paragraphIndent != state.paragraphIndent { result.paragraphIndent = nil }
            if result.lineSpacing != state.lineSpacing { result.lineSpacing = nil }
            if result.spacingBefore != state.spacingBefore { result.spacingBefore = nil }
            if result.spacingAfter != state.spacingAfter { result.spacingAfter = nil }
            result.inTable = result.inTable || state.inTable
        }
        return result
    }

    private static func formatState(_ attributes: [NSAttributedString.Key: Any]) -> RichFormatState {
        let font = attributes[.font] as? NSFont ?? NSFont.systemFont(ofSize: 18)
        let traits = NSFontManager.shared.traits(of: font)
        let paragraph = attributes[.paragraphStyle] as? NSParagraphStyle ?? .default
        var result = RichFormatState()
        result.bold = traits.contains(.boldFontMask)
        result.italic = traits.contains(.italicFontMask)
        result.underline = (attributes[.underlineStyle] as? Int ?? 0) != 0
        result.strikethrough = (attributes[.strikethroughStyle] as? Int ?? 0) != 0
        result.linked = attributes[.link] != nil
        result.fontFamily = font.familyName
        result.fontSize = font.pointSize
        if result.bold == true, let heading = [30: "heading1", 26: "heading2", 22: "heading3"][Int(font.pointSize)], font.pointSize == CGFloat(Int(font.pointSize)) {
            result.heading = heading
        }
        result.alignment = paragraph.alignment == .natural ? .left : paragraph.alignment
        if let list = paragraph.textLists.last { result.list = list.isOrdered ? "number" : "bullet" }
        result.inTable = !paragraph.textBlocks.isEmpty
        result.firstLineIndent = paragraph.firstLineHeadIndent
        result.paragraphIndent = paragraph.headIndent
        result.lineSpacing = paragraph.lineSpacing
        result.spacingBefore = paragraph.paragraphSpacingBefore
        result.spacingAfter = paragraph.paragraphSpacing
        return result
    }

    func richFormat(_ command: RichCommand, document: WritingDocument) {
        guard document.format == .rtf, documentID == document.id, let view = textView,
              view.isEditable, !view.hasMarkedText(), let storage = view.textStorage,
              NSMaxRange(view.selectedRange()) <= storage.length else { return }
        let state = Self.formatState(view)
        let selection = view.selectedRange()
        let bodySize = CGFloat((view as? ClearlineTextView)?.state?.preferences.textSize ?? 18)
        switch command {
        case .bold, .italic:
            let trait: NSFontTraitMask = command == .bold ? .boldFontMask : .italicFontMask
            let remove = (command == .bold ? state.bold : state.italic) == true
            Self.changeAttributes(in: view, range: selection, action: String(describing: command).capitalized) { attributes in
                let font = attributes[.font] as? NSFont ?? NSFont.systemFont(ofSize: bodySize)
                attributes[.font] = remove ? NSFontManager.shared.convert(font, toNotHaveTrait: trait) : NSFontManager.shared.convert(font, toHaveTrait: trait)
            }
        case .underline, .strikethrough:
            let key: NSAttributedString.Key = command == .underline ? .underlineStyle : .strikethroughStyle
            let enabled = (command == .underline ? state.underline : state.strikethrough) != true
            Self.changeAttributes(in: view, range: selection, action: String(describing: command).capitalized) { attributes in
                attributes[key] = enabled ? NSUnderlineStyle.single.rawValue : nil
            }
        case .clear:
            Self.changeAttributes(in: view, range: selection, action: "Clear formatting") { attributes in
                for key: NSAttributedString.Key in [.underlineStyle, .underlineColor, .strikethroughStyle, .strikethroughColor, .link, .kern, .backgroundColor, .baselineOffset, .strokeWidth, .strokeColor, .obliqueness, .expansion, .shadow] {
                    attributes.removeValue(forKey: key)
                }
                attributes[.font] = NSFont.systemFont(ofSize: bodySize)
                attributes[.foregroundColor] = NSColor.labelColor
            }
        case .body, .heading1, .heading2, .heading3:
            let size: CGFloat = [RichCommand.heading1: 30, .heading2: 26, .heading3: 22][command] ?? bodySize
            Self.changeAttributes(in: view, range: Self.paragraphRange(view), action: "Paragraph preset") { attributes in
                attributes[.font] = NSFont.systemFont(ofSize: size, weight: command == .body ? .regular : .bold)
            }
        case .font(let value):
            guard NSFontManager.shared.availableFontFamilies.contains(value) else { return }
            Self.changeAttributes(in: view, range: selection, action: "Font family") { attributes in
                let font = attributes[.font] as? NSFont ?? NSFont.systemFont(ofSize: bodySize)
                attributes[.font] = NSFontManager.shared.convert(font, toFamily: value)
            }
        case .size(let size):
            guard size.isFinite, (6...144).contains(size) else { return }
            Self.changeAttributes(in: view, range: selection, action: "Font size") { attributes in
                let font = attributes[.font] as? NSFont ?? NSFont.systemFont(ofSize: bodySize)
                attributes[.font] = NSFontManager.shared.convert(font, toSize: size)
            }
        case .link:
            var linkRange = selection
            var existingLink: Any?
            if selection.length == 0, storage.length > 0 {
                let offset = min(selection.location, storage.length - 1)
                var effective = NSRange()
                existingLink = storage.attribute(.link, at: offset, longestEffectiveRange: &effective, in: NSRange(location: 0, length: storage.length))
                if existingLink != nil, view.typingAttributes[.link] != nil { linkRange = effective }
            } else if selection.length > 0 {
                existingLink = storage.attribute(.link, at: selection.location, effectiveRange: nil)
            }
            let alert = NSAlert()
            alert.messageText = "Edit link"
            alert.informativeText = "Enter a web address. Leave the field empty to remove the link."
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
            field.placeholderString = "https://example.com"
            if let url = existingLink { field.stringValue = String(describing: url) }
            alert.accessoryView = field
            alert.addButton(withTitle: "Apply")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let address = field.stringValue
            let url = URL(string: address)
            guard address.isEmpty || (url?.host != nil && ["http", "https"].contains(url?.scheme?.lowercased() ?? "")) else { NSSound.beep(); return }
            Self.changeAttributes(in: view, range: linkRange, action: "Link") { attributes in
                attributes[.link] = address.isEmpty ? nil : url
            }
        case .bullet, .number:
            guard !state.inTable else { return }
            let type = command == .number ? "number" : "bullet"
            Self.changeList(in: view, action: type == "number" ? "Numbered list" : "Bulleted list") { paragraph in
                if state.list == type { Self.removeList(from: paragraph) }
                else {
                    let list = NSTextList(markerFormat: type == "number" ? Self.decimalMarker : .disc, options: 0)
                    paragraph.textLists = Array(paragraph.textLists.dropLast()) + [list]
                    Self.setListIndent(paragraph)
                }
            }
        case .indent, .outdent:
            if state.list != "none", state.list != nil, !state.inTable {
                Self.shiftList(in: view, deeper: command == .indent)
            } else {
                Self.changeParagraphs(in: view, action: String(describing: command).capitalized) { paragraph in
                    let delta: CGFloat = command == .indent ? 24 : -24
                    paragraph.headIndent = max(0, paragraph.headIndent + delta)
                    paragraph.firstLineHeadIndent = max(0, paragraph.firstLineHeadIndent + delta)
                }
            }
        case .left, .center, .right, .justify:
            let alignment: NSTextAlignment = [RichCommand.left: .left, .center: .center, .right: .right, .justify: .justified][command] ?? .left
            Self.changeParagraphs(in: view, action: "Paragraph alignment") { $0.alignment = alignment }
        case .spacing(let metric, let amount):
            guard amount.isFinite, (0...300).contains(amount) else { return }
            Self.changeParagraphs(in: view, action: "Paragraph spacing and indents") { paragraph in
                switch metric {
                case .firstLineIndent: paragraph.firstLineHeadIndent = amount
                case .paragraphIndent: paragraph.headIndent = amount
                case .lineSpacing: paragraph.lineSpacing = amount
                case .spacingBefore: paragraph.paragraphSpacingBefore = amount
                case .spacingAfter: paragraph.paragraphSpacing = amount
                }
            }
        }
        view.window?.makeFirstResponder(view)
    }

    private static func paragraphRange(_ view: NSTextView) -> NSRange {
        (view.string as NSString).paragraphRange(for: view.selectedRange())
    }

    private static func changeAttributes(in view: NSTextView, range: NSRange, action: String, transform: (inout [NSAttributedString.Key: Any]) -> Void) {
        guard let storage = view.textStorage else { return }
        let originalTyping = view.typingAttributes
        if range.length == 0 {
            var attributes = view.typingAttributes
            transform(&attributes)
            view.typingAttributes = attributes
            return
        }
        view.breakUndoCoalescing()
        view.undoManager?.beginUndoGrouping()
        defer { view.undoManager?.endUndoGrouping(); view.undoManager?.setActionName(action) }
        guard view.shouldChangeText(in: range, replacementString: nil) else { return }
        let copy = storage.attributedSubstring(from: range)
        storage.beginEditing()
        copy.enumerateAttributes(in: NSRange(location: 0, length: copy.length)) { original, subrange, _ in
            var attributes = original
            transform(&attributes)
            storage.setAttributes(attributes, range: NSRange(location: range.location + subrange.location, length: subrange.length))
        }
        storage.endEditing()
        if view.selectedRange().length == 0 {
            var attributes = originalTyping
            transform(&attributes)
            view.typingAttributes = attributes
        }
        view.didChangeText()
    }

    private static func changeParagraphs(in view: NSTextView, action: String, transform: (NSMutableParagraphStyle) -> Void) {
        changeAttributes(in: view, range: paragraphRange(view), action: action) { attributes in
            let style = (attributes[.paragraphStyle] as? NSParagraphStyle ?? .default).mutableCopy() as! NSMutableParagraphStyle
            transform(style)
            attributes[.paragraphStyle] = style
        }
    }

    private static func paragraphStyle(in value: NSAttributedString, at offset: Int) -> NSParagraphStyle {
        guard offset < value.length else { return .default }
        return value.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle ?? .default
    }

    private static func removeList(from paragraph: NSMutableParagraphStyle) {
        paragraph.textLists = []
        paragraph.firstLineHeadIndent = 0
        paragraph.headIndent = 0
        paragraph.tabStops = NSParagraphStyle.default.tabStops
    }

    private static func setListIndent(_ paragraph: NSMutableParagraphStyle) {
        let offset = CGFloat(max(0, paragraph.textLists.count - 1)) * 24
        paragraph.firstLineHeadIndent = offset
        paragraph.headIndent = offset + 38
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: offset + 10), NSTextTab(textAlignment: .left, location: offset + 38)] + NSParagraphStyle.default.tabStops.filter { $0.location > offset + 38 }
    }

    /// The marker is semantic only when its paragraph has native list metadata.
    static func listMarkerRange(in value: NSAttributedString, at offset: Int) -> NSRange? {
        guard offset >= 0, offset < value.length else { return nil }
        let string = value.string as NSString
        let paragraph = string.paragraphRange(for: NSRange(location: offset, length: 0))
        guard paragraph.length > 0, !paragraphStyle(in: value, at: paragraph.location).textLists.isEmpty,
              string.character(at: paragraph.location) == 9 else { return nil }
        let remaining = NSRange(location: paragraph.location + 1, length: paragraph.length - 1)
        let end = string.range(of: "\t", options: [], range: remaining)
        guard end.location != NSNotFound else { return nil }
        return NSRange(location: paragraph.location, length: NSMaxRange(end) - paragraph.location)
    }

    static func permitsListTextChange(in view: NSTextView, range: NSRange, replacement: String?) -> Bool {
        guard view.isRichText, let replacement, let storage = view.textStorage, storage.length > 0 else { return true }
        guard range.location >= 0, NSMaxRange(range) <= storage.length else { return false }
        let string = storage.string as NSString
        // Edits inside an item's body are ordinary text edits. Keep the native marker and separator intact.
        let touched = string.paragraphRange(for: range)
        var cursor = touched.location
        while cursor < NSMaxRange(touched) {
            let paragraph = string.paragraphRange(for: NSRange(location: cursor, length: 0))
            if !paragraphStyle(in: storage, at: cursor).textLists.isEmpty {
                if let marker = listMarkerRange(in: storage, at: cursor),
                   range.location < NSMaxRange(marker), NSMaxRange(range) > marker.location || range.length == 0 { return false }
                if range.length > 0, paragraph.length > 0, string.substring(with: paragraph).last?.isNewline == true,
                   NSMaxRange(range) >= NSMaxRange(paragraph) { return false }
                if replacement.contains(where: \.isNewline) { return false }
            }
            cursor = NSMaxRange(paragraph)
        }
        if range.length > 0, NSMaxRange(range) < storage.length,
           string.character(at: NSMaxRange(range) - 1) == 10,
           !paragraphStyle(in: storage, at: NSMaxRange(range)).textLists.isEmpty { return false }
        // A trailing empty non-list paragraph has no character to enumerate.
        return true
    }

    /// Moving the caret past a list's last newline must start a normal paragraph.
    /// Preserve inline typing choices while synchronizing the native list style.
    static func syncListTypingStyle(in view: NSTextView) {
        let selection = view.selectedRange()
        guard view.isRichText, selection.length == 0, !view.hasMarkedText(), let storage = view.textStorage,
              selection.location <= storage.length else { return }
        let paragraph = (view.string as NSString).paragraphRange(for: selection)
        var attributes = view.typingAttributes
        let typed = attributes[.paragraphStyle] as? NSParagraphStyle ?? .default
        let actual = paragraphStyle(in: storage, at: paragraph.location)
        guard typed.textLists != actual.textLists else { return }
        if paragraph.length == 0 {
            let style = typed.mutableCopy() as! NSMutableParagraphStyle
            removeList(from: style)
            attributes[.paragraphStyle] = style
        } else {
            attributes[.paragraphStyle] = actual
        }
        view.typingAttributes = attributes
    }

    private static func changeList(in view: NSTextView, action: String, transform: (NSMutableParagraphStyle) -> Void) {
        guard let storage = view.textStorage else { return }
        let selected = paragraphRange(view)
        let original = NSAttributedString(attributedString: storage)
        let updated = NSMutableAttributedString(attributedString: original)
        var selection = view.selectedRange()
        var cursor = selected.location
        var end = NSMaxRange(selected)
        repeat {
            var paragraph = (updated.string as NSString).paragraphRange(for: NSRange(location: cursor, length: 0))
            let attributes = paragraph.length > 0 ? updated.attributes(at: cursor, effectiveRange: nil) : view.typingAttributes
            let style = (attributes[.paragraphStyle] as? NSParagraphStyle ?? .default).mutableCopy() as! NSMutableParagraphStyle
            guard style.textBlocks.isEmpty else { return }
            let oldMarker = listMarkerRange(in: updated, at: cursor) ?? NSRange(location: cursor, length: 0)
            transform(style)
            var marker = ""
            if let list = style.textLists.last { marker = "\t\(list.marker(forItemNumber: list.startingItemNumber))\t" }
            var markerAttributes = attributes
            markerAttributes[.paragraphStyle] = style
            markerAttributes.removeValue(forKey: .link)
            let delta = marker.utf16.count - oldMarker.length
            replaceMarker(in: updated, range: oldMarker, marker: marker, attributes: markerAttributes, selection: &selection)
            paragraph.length += delta
            if paragraph.length > 0 { updated.addAttribute(.paragraphStyle, value: style, range: paragraph) }
            cursor = NSMaxRange(paragraph)
            end += delta
        } while cursor < end
        renumberLists(in: updated, selection: &selection)
        applyListChange(updated, to: view, selection: selection, action: action)
    }

    private static func replaceMarker(in value: NSMutableAttributedString, range: NSRange, marker: String, attributes: [NSAttributedString.Key: Any], selection: inout NSRange) {
        guard (value.string as NSString).substring(with: range) != marker else { return }
        let delta = marker.utf16.count - range.length
        func adjust(_ offset: Int) -> Int {
            if offset < range.location { return offset }
            if offset <= NSMaxRange(range) { return range.location + marker.utf16.count }
            return offset + delta
        }
        let start = adjust(selection.location)
        let end = adjust(NSMaxRange(selection))
        selection = NSRange(location: start, length: end - start)
        value.replaceCharacters(in: range, with: NSAttributedString(string: marker, attributes: attributes))
    }

    private static func renumberLists(in value: NSMutableAttributedString, selection: inout NSRange) {
        let source = value.string as NSString
        let touched = source.paragraphRange(for: selection)
        var cursor = touched.location
        var end = NSMaxRange(touched)
        // Include the enclosing contiguous run on either side of the edited
        // paragraphs. Other lists may have an intentional starting number.
        while cursor > 0, !paragraphStyle(in: value, at: cursor - 1).textLists.isEmpty {
            cursor = source.paragraphRange(for: NSRange(location: cursor - 1, length: 0)).location
        }
        while end < value.length, !paragraphStyle(in: value, at: end).textLists.isEmpty {
            end = NSMaxRange(source.paragraphRange(for: NSRange(location: end, length: 0)))
        }
        var active: [NSTextList] = []
        var numbers: [Int] = []
        while cursor < end {
            var paragraph = (value.string as NSString).paragraphRange(for: NSRange(location: cursor, length: 0))
            let originalStyle = paragraphStyle(in: value, at: cursor)
            let lists = originalStyle.textLists
            if lists.isEmpty || !originalStyle.textBlocks.isEmpty {
                active.removeAll(); numbers.removeAll()
                cursor = NSMaxRange(paragraph)
                continue
            }
            let style = originalStyle.mutableCopy() as! NSMutableParagraphStyle
            // Reuse native list instances for consecutive items and their enclosing levels.
            let common = zip(active, lists).prefix {
                $0.0.markerFormat == $0.1.markerFormat && $0.0.startingItemNumber == $0.1.startingItemNumber
            }.count
            active = Array(active.prefix(common)) + Array(lists.dropFirst(common))
            numbers = Array(numbers.prefix(common)) + lists.dropFirst(common).map { $0.startingItemNumber - 1 }
            numbers[numbers.count - 1] += 1
            style.textLists = active
            let list = active[active.count - 1]
            let marker = "\t\(list.marker(forItemNumber: numbers[numbers.count - 1]))\t"
            let previous = listMarkerRange(in: value, at: cursor) ?? NSRange(location: cursor, length: 0)
            var attributes = value.attributes(at: cursor, effectiveRange: nil)
            attributes[.paragraphStyle] = style; attributes.removeValue(forKey: .link)
            replaceMarker(in: value, range: previous, marker: marker, attributes: attributes, selection: &selection)
            let delta = marker.utf16.count - previous.length
            paragraph.length += delta
            end += delta
            value.addAttribute(.paragraphStyle, value: style, range: paragraph)
            cursor = NSMaxRange(paragraph)
        }
    }

    private static func applyListChange(_ value: NSAttributedString, to view: NSTextView, selection: NSRange, action: String) {
        guard let storage = view.textStorage, !storage.isEqual(to: value) else { return }
        let range = NSRange(location: 0, length: storage.length)
        view.breakUndoCoalescing()
        view.undoManager?.beginUndoGrouping()
        defer { view.undoManager?.endUndoGrouping(); view.undoManager?.setActionName(action) }
        guard view.preflightStructure(range, with: value.string) else { return }
        storage.setAttributedString(value)
        view.setSelectedRange(selection)
        view.didChangeText()
        view.scrollRangeToVisible(selection)
    }

    private static func shiftList(in view: NSTextView, deeper: Bool) {
        changeList(in: view, action: deeper ? "Increase list level" : "Decrease list level") { style in
            guard let last = style.textLists.last else { return }
            if deeper {
                guard style.textLists.count < 8 else { return }
                style.textLists.append(NSTextList(markerFormat: last.markerFormat, options: 0))
            } else {
                style.textLists.removeLast()
            }
            if style.textLists.isEmpty { removeList(from: style) }
            else { setListIndent(style) }
        }
    }

    func handleListCommand(_ selector: Selector, in view: NSTextView) -> Bool {
        guard view.isRichText, !view.hasMarkedText(), let storage = view.textStorage, storage.length > 0 else { return false }
        let selection = view.selectedRange()
        let paragraph = (view.string as NSString).paragraphRange(for: NSRange(location: selection.location, length: 0))
        guard paragraph.length > 0 else { return false }
        let style = Self.paragraphStyle(in: storage, at: paragraph.location)
        guard !style.textLists.isEmpty, style.textBlocks.isEmpty else { return false }
        let marker = Self.listMarkerRange(in: storage, at: paragraph.location) ?? NSRange(location: paragraph.location, length: 0)
        let bodyStart = NSMaxRange(marker)
        if selector == #selector(NSResponder.insertTab(_:)) || selector == #selector(NSResponder.insertBacktab(_:)) {
            Self.shiftList(in: view, deeper: selector == #selector(NSResponder.insertTab(_:)))
            return true
        }
        let bodyEnd = NSMaxRange(paragraph) - ((storage.string as NSString).substring(with: paragraph).last?.isNewline == true ? 1 : 0)
        if selector == #selector(NSResponder.deleteBackward(_:)), selection.length == 0, selection.location <= bodyStart {
            Self.shiftList(in: view, deeper: false)
            return true
        }
        if selector == #selector(NSResponder.deleteBackward(_:)) || selector == #selector(NSResponder.deleteForward(_:)), selection.length > 0 {
            // Deleting entire selected list items also removes their markers and renumbers what follows.
            let selected = Self.paragraphRange(view)
            if selected == selection, allListItems(in: storage, range: selection) {
                let updated = NSMutableAttributedString(attributedString: storage)
                updated.deleteCharacters(in: selection)
                var caret = NSRange(location: selection.location, length: 0)
                Self.renumberLists(in: updated, selection: &caret)
                Self.applyListChange(updated, to: view, selection: caret, action: "Delete list items")
                return true
            }
        }
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        guard NSMaxRange(selection) <= bodyEnd else { NSSound.beep(); return true }
        if bodyStart == bodyEnd {
            Self.changeList(in: view, action: "Exit list", transform: Self.removeList)
            var attributes = view.typingAttributes
            let paragraphStyle = style.mutableCopy() as! NSMutableParagraphStyle
            Self.removeList(from: paragraphStyle)
            attributes[.paragraphStyle] = paragraphStyle
            view.typingAttributes = attributes
            return true
        }
        let updated = NSMutableAttributedString(attributedString: storage)
        let start = max(bodyStart, selection.location)
        var attributes = view.typingAttributes
        attributes[.paragraphStyle] = style
        attributes.removeValue(forKey: .link)
        let list = style.textLists.last!
        let next = "\n\t\(list.marker(forItemNumber: list.startingItemNumber))\t"
        updated.replaceCharacters(in: NSRange(location: start, length: max(0, NSMaxRange(selection) - start)), with: NSAttributedString(string: next, attributes: attributes))
        var caret = NSRange(location: start + next.utf16.count, length: 0)
        Self.renumberLists(in: updated, selection: &caret)
        Self.applyListChange(updated, to: view, selection: caret, action: "Continue list")
        return true
    }

    private func allListItems(in value: NSAttributedString, range: NSRange) -> Bool {
        let string = value.string as NSString
        var cursor = range.location
        while cursor < NSMaxRange(range) {
            let style = Self.paragraphStyle(in: value, at: cursor)
            guard !style.textLists.isEmpty, style.textBlocks.isEmpty else { return false }
            cursor = NSMaxRange(string.paragraphRange(for: NSRange(location: cursor, length: 0)))
        }
        return true
    }
}
