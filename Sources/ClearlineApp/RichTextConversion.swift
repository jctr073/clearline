import AppKit
import ClearlineCore

/// Source-backed Markdown conversion. The preview deliberately takes a different
/// path: its layout placeholders and visual list bullets cannot be edited.
@MainActor
enum RichTextConversion {
    struct Result {
        let content: NSAttributedString
        let warnings: [String]
    }

    private struct Line {
        let text: String
        let range: NSRange
        var isBlank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private struct Block {
        var runs: [AttributedString.Runs.Run]
        var lines: ClosedRange<Int>
    }

    static func literal(_ text: String, textSize: Double) -> NSAttributedString {
        NSAttributedString(string: text, attributes: bodyAttributes(textSize))
    }

    static func normalizedLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    static func plainText(_ source: String, textSize: Double) -> Result {
        let normalized = normalizedLineEndings(source)
        let warnings = normalized != source ? ["Windows or older Mac line endings will become standard line breaks."] : []
        return Result(content: literal(normalized, textSize: textSize), warnings: warnings)
    }

    static func markdown(_ input: String, textSize: Double) -> Result {
        let source = normalizedLineEndings(input)
        let initialWarnings = source != input ? ["Windows or older Mac line endings will become standard line breaks."] : []
        let base = bodyAttributes(textSize)
        let output = NSMutableAttributedString(string: "")
        let sourceString = source as NSString
        let lines = sourceLines(sourceString)
        guard lines.contains(where: { !$0.isBlank }) else { return Result(content: literal(source, textSize: textSize), warnings: initialWarnings) }
        guard !source.contains("\0"), let parsed = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .full, failurePolicy: .throwError, appliesSourcePositionAttributes: true)) else {
            return Result(content: literal(source, textSize: textSize), warnings: initialWarnings + ["The Markdown parser could not read this document. All source text will be kept literally."])
        }

        var blocks = [Block]()
        var covered = Set<Int>()
        var reasons = [Int: String]()
        var listStyles = [Int: NSTextList]()
        var itemBlocks = [Int: [ClosedRange<Int>]]()

        // The parser provides inline formatting and block identity. Source lines
        // account for constructs with no rendered run (e.g. empty images,
        // reference definitions, or thematic breaks).
        var runs = [AttributedString.Runs.Run]()
        var previousIdentity: Int?
        func finishBlock() {
            defer { runs.removeAll() }
            let positions = runs.compactMap(\.markdownSourcePosition)
            guard let start = positions.map(\.startLine).min(), let end = positions.map(\.endLine).max(),
                  start >= 1, start <= end, end <= lines.count else { return }
            var range = (start - 1)...(end - 1)
            if runs.first?.presentationIntent?.components.first.map({ if case .header = $0.kind { return true }; return false }) == true,
               range.upperBound + 1 < lines.count,
               matches(lines[range.lowerBound].text, #"^ {0,3}#{1,6}(?:\s|$)"#) == false,
               matches(lines[range.upperBound + 1].text, #"^ {0,3}(=+|-+)\s*$"#) {
                range = range.lowerBound...(range.upperBound + 1)
            }
            let block = Block(runs: runs, lines: range)
            blocks.append(block)
            if let item = runs.first?.presentationIntent?.components.first(where: { if case .listItem = $0.kind { return true }; return false }) {
                itemBlocks[item.identity, default: []].append(range)
            }
            covered.formUnion(range)
            if let reason = unsupportedBlock(block) {
                for line in range { reasons[line] = reason }
            }
        }

        for run in parsed.runs {
            let identity = run.presentationIntent?.components.first?.identity
            if !runs.isEmpty && (identity != previousIdentity || identity == nil) { finishBlock() }
            runs.append(run)
            previousIdentity = identity
        }
        finishBlock()
        for ranges in itemBlocks.values where ranges.count > 1 {
            let range = ranges[0].lowerBound...ranges[ranges.count - 1].upperBound
            covered.formUnion(range)
            for line in range { reasons[line] = "A list item contains multiple block paragraphs." }
        }

        // A top-level table is reconstructed from its source grid. Empty cells
        // receive a styled newline, including the last cell in the last row.
        var tables = [Int: (end: Int, content: NSAttributedString?)]()
        var tableLines = Set<Int>()
        for block in MarkdownTable.blocks(in: source) {
            guard let start = lines.firstIndex(where: { $0.range.location == block.range.location }),
                  let end = lines.lastIndex(where: { $0.range.location < NSMaxRange(block.range) }) else { continue }
            let range = start...end
            let content = renderTable(block.table, textSize: textSize)
            let valid = !block.hasExtraCells && content != nil && range.allSatisfy { reasons[$0] == nil }
            tables[start] = (end, valid ? content : nil)
            covered.formUnion(range)
            tableLines.formUnion(range)
            if !valid {
                for line in range { reasons[line] = "A table contains unsupported syntax, extra cells, or exceeds the editable table limits." }
            }
        }

        for block in blocks where block.runs.first?.presentationIntent?.components.contains(where: { if case .table = $0.kind { return true }; return false }) == true {
            for line in block.lines where !tableLines.contains(line) { reasons[line] = "A nested or unsupported table." }
        }
        for index in lines.indices where !lines[index].isBlank {
            let line = lines[index].text
            if !covered.contains(index) {
                reasons[index] = reasons[index] ?? "Markdown syntax with no editable rendering."
            } else if matches(line, #"(!\s*\[|\[\s*\]\s*(?:\(|\[)|^\s*\[[^\]]+\]:)"#) {
                reasons[index] = reasons[index] ?? "An image, empty link, or reference definition."
            }
        }

        // Reject an entire contiguous source passage if any of its runs is
        // unsupported. This keeps its original syntax, even when a Markdown
        // construct stretches over multiple lines or consumes adjacent text.
        var warnings = initialWarnings
        var cursor = 0
        var blockIndex = 0
        while cursor < lines.count {
            if let table = tables[cursor], let content = table.content,
               (cursor...table.end).allSatisfy({ reasons[$0] == nil }) {
                append(content, to: output, base: base)
                cursor = table.end + 1
                continue
            }
            if lines[cursor].isBlank && !covered.contains(cursor) { cursor += 1; continue }
            let start = cursor
            while cursor < lines.count,
                  (!lines[cursor].isBlank || covered.contains(cursor)),
                  (cursor == start || tables[cursor] == nil) {
                cursor += 1
            }
            // An unsupported table must stay intact as source.
            if let table = tables[start] { cursor = max(cursor, table.end + 1) }
            let end = cursor - 1
            let range = start...end
            let passage = NSRange(location: lines[start].range.location, length: NSMaxRange(lines[end].range) - lines[start].range.location)
            while blockIndex < blocks.count && blocks[blockIndex].lines.upperBound < start { blockIndex += 1 }
            var matchingBlocks = [Block]()
            while blockIndex < blocks.count && blocks[blockIndex].lines.lowerBound <= end {
                matchingBlocks.append(blocks[blockIndex])
                blockIndex += 1
            }
            if let badLine = range.first(where: { reasons[$0] != nil }) {
                let reason = reasons[badLine]!
                let sample = String(lines[badLine].text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
                warnings.append("Line \(badLine + 1): \(reason) \(sample)")
                append(literal(sourceString.substring(with: passage), textSize: textSize), to: output, base: base)
            } else if matchingBlocks.isEmpty || matchingBlocks.contains(where: { !range.contains($0.lines.lowerBound) || !range.contains($0.lines.upperBound) }) {
                warnings.append("Line \(start + 1): This passage could not be mapped reliably to editable text.")
                append(literal(sourceString.substring(with: passage), textSize: textSize), to: output, base: base)
            } else {
                for block in matchingBlocks {
                    let content = renderBlock(block, in: parsed, textSize: textSize, listStyles: &listStyles)
                    append(content, to: output, base: base)
                }
            }
        }
        return Result(content: output, warnings: warnings)
    }

    private static func sourceLines(_ source: NSString) -> [Line] {
        var lines = [Line](), offset = 0
        while offset < source.length {
            var start = 0, end = 0, contentEnd = 0
            source.getLineStart(&start, end: &end, contentsEnd: &contentEnd, for: NSRange(location: offset, length: 0))
            let range = NSRange(location: start, length: end - start)
            lines.append(Line(text: source.substring(with: NSRange(location: start, length: contentEnd - start)), range: range))
            offset = end
        }
        return lines
    }

    private static func matches(_ source: String, _ pattern: String) -> Bool {
        source.range(of: pattern, options: .regularExpression) != nil
    }

    private static func unsupportedInline(_ run: AttributedString.Runs.Run) -> Bool {
        if run.imageURL != nil || run.alternateDescription != nil { return true }
        if let link = run.link, !["http", "https", "mailto"].contains(link.scheme?.lowercased() ?? "") { return true }
        let supported: InlinePresentationIntent = [.emphasized, .stronglyEmphasized, .strikethrough, .code, .softBreak, .lineBreak]
        return (run.inlinePresentationIntent ?? []).subtracting(supported) != []
    }

    private static func unsupportedBlock(_ block: Block) -> String? {
        for run in block.runs {
            if unsupportedInline(run) { return "An image, HTML, link title, non-web link, or other unsupported inline markup." }
            if run.inlinePresentationIntent?.contains(.lineBreak) == true { return "A hard line break requires its original source syntax." }
            for component in run.presentationIntent?.components ?? [] {
                switch component.kind {
                case .paragraph, .listItem, .orderedList, .unorderedList, .table, .tableCell, .tableHeaderRow, .tableRow:
                    break
                case .header(let level) where (1...3).contains(level):
                    break
                default:
                    return "A block uses Markdown formatting outside the editor's supported styles."
                }
            }
        }
        return nil
    }

    private static func bodyAttributes(_ textSize: Double) -> [NSAttributedString.Key: Any] {
        RichContent.body(CGFloat(textSize))
    }

    private static func inlineAttributes(_ run: AttributedString.Runs.Run, base: [NSAttributedString.Key: Any], size: Double, bold: Bool = false) -> [NSAttributedString.Key: Any] {
        var attributes = base
        let intent = run.inlinePresentationIntent ?? []
        let weight: NSFont.Weight = bold || intent.contains(.stronglyEmphasized) ? .bold : .regular
        var font = intent.contains(.code) ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        attributes[.font] = font
        if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let link = run.link {
            attributes[.link] = link
            attributes[.foregroundColor] = NSColor.linkColor
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        return attributes
    }

    private static func renderBlock(_ block: Block, in parsed: AttributedString, textSize: Double, listStyles: inout [Int: NSTextList]) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        var base = bodyAttributes(textSize)
        let paragraph = (base[.paragraphStyle] as! NSParagraphStyle).mutableCopy() as! NSMutableParagraphStyle
        var size = textSize, heading = false
        let components = block.runs.first?.presentationIntent?.components ?? []
        for component in components {
            if case .header(let level) = component.kind {
                heading = true
                size = [30, 26, 22][level - 1]
                paragraph.paragraphSpacingBefore = 10
            }
        }

        var lists = [NSTextList]()
        var ordinal = 1
        var pendingList: PresentationIntent.IntentType?
        for component in components.reversed() {
            switch component.kind {
            case .orderedList, .unorderedList:
                pendingList = component
            case .listItem(let number):
                guard let listComponent = pendingList else { continue }
                ordinal = number
                let list: NSTextList
                if let existing = listStyles[listComponent.identity] {
                    list = existing
                } else {
                    let ordered = listComponent.kind == .orderedList
                    list = NSTextList(markerFormat: ordered ? .init(rawValue: "{decimal}.") : .disc, options: 0)
                    if ordered { list.startingItemNumber = number }
                    listStyles[listComponent.identity] = list
                }
                lists.append(list)
                pendingList = nil
            default: break
            }
        }
        if let list = lists.last {
            paragraph.headIndent = CGFloat(36 + (lists.count - 1) * 24)
            paragraph.firstLineHeadIndent = paragraph.headIndent - 24
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: paragraph.firstLineHeadIndent + 8), NSTextTab(textAlignment: .left, location: paragraph.headIndent)]
            paragraph.textLists = lists
            paragraph.paragraphSpacing = 4
            base[.paragraphStyle] = paragraph
            result.append(NSAttributedString(string: "\t\(list.marker(forItemNumber: ordinal))\t", attributes: base))
        }
        base[.paragraphStyle] = paragraph
        for run in block.runs {
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: inlineAttributes(run, base: base, size: size, bold: heading)))
        }
        return result
    }

    private static func renderTable(_ grid: MarkdownTable, textSize: Double) -> NSAttributedString? {
        guard (1...20).contains(grid.header.count), grid.rows.count <= 200 else { return nil }
        let table = MarkdownRenderer.makeTable(columns: grid.header.count)
        let result = NSMutableAttributedString(string: "")
        let rows = [grid.header] + grid.rows
        for (row, values) in rows.enumerated() {
            for (column, text) in values.enumerated() {
                guard !matches(text, #"(!\s*\[|\[\s*\]\s*(?:\(|\[))"#),
                      let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .throwError)),
                      !parsed.runs.contains(where: unsupportedInline) else { return nil }
                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = [MarkdownRenderer.tableCell(table: table, row: row, column: column)]
                paragraph.lineSpacing = 3
                switch grid.alignments[column] {
                case .left: paragraph.alignment = .left
                case .center: paragraph.alignment = .center
                case .right: paragraph.alignment = .right
                }
                let base: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: textSize, weight: row == 0 ? .bold : .regular),
                    .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
                ]
                for run in parsed.runs {
                    result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: inlineAttributes(run, base: base, size: textSize, bold: row == 0)))
                }
                result.append(NSAttributedString(string: "\n", attributes: base))
            }
        }
        return result
    }

    private static func append(_ content: NSAttributedString, to output: NSMutableAttributedString, base: [NSAttributedString.Key: Any]) {
        if output.length > 0 && !output.string.hasSuffix("\n") && !output.string.hasSuffix("\r") {
            var attributes = base
            attributes[.paragraphStyle] = output.attribute(.paragraphStyle, at: output.length - 1, effectiveRange: nil)
            output.append(NSAttributedString(string: "\n", attributes: attributes))
        }
        output.append(content)
    }
}
