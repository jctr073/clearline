import AppKit
import ClearlineCore
import SwiftUI

/// Shared formatting actions for the application menu and the toolbar overflow.
struct RichFormatMenu: View {
    @ObservedObject var state: AppState
    var shortcuts = false

    var body: some View {
        Menu("Paragraph style") { styles }
        Menu("Font family") { fonts }
        Menu("Font size") { sizes }
        Divider()
        if shortcuts {
            action("Bold", .bold, active: state.formatState.bold).keyboardShortcut("b")
            action("Italic", .italic, active: state.formatState.italic).keyboardShortcut("i")
            action("Underline", .underline, active: state.formatState.underline).keyboardShortcut("u")
        } else {
            action("Bold", .bold, active: state.formatState.bold)
            action("Italic", .italic, active: state.formatState.italic)
            action("Underline", .underline, active: state.formatState.underline)
        }
        action("Strikethrough", .strikethrough, active: state.formatState.strikethrough)
        action("Link…", .link, active: state.formatState.linked)
        action("Clear formatting", .clear)
        Divider()
        Menu("Paragraph") { paragraphs }
        action("Bullets", .bullet, active: state.formatState.list.map { $0 == "bullet" }).disabled(state.inRichTable)
        action("Numbering", .number, active: state.formatState.list.map { $0 == "number" }).disabled(state.inRichTable)
    }

    @ViewBuilder var styles: some View {
        ForEach([("Body", RichCommand.body), ("Heading 1", .heading1), ("Heading 2", .heading2), ("Heading 3", .heading3)], id: \.1) { item in
            action(item.0, item.1, active: state.formatState.heading.map { $0 == String(describing: item.1) })
        }
    }

    @ViewBuilder var fonts: some View {
        ForEach(NSFontManager.shared.availableFontFamilies.sorted(), id: \.self) { family in
            action(family, .font(family), active: state.formatState.fontFamily.map { $0 == family })
        }
    }

    @ViewBuilder var sizes: some View {
        measurements(RichCommand.size, values: [9, 10, 11, 12, 14, 16, 18, 20, 24, 28, 32, 36, 48, 72], current: state.formatState.fontSize, prompt: "Font size", range: 6...144)
    }

    @ViewBuilder var paragraphs: some View {
        action("Align left", .left, active: state.formatState.alignment.map { $0 == .left || $0 == .natural })
        action("Center", .center, active: state.formatState.alignment.map { $0 == .center })
        action("Align right", .right, active: state.formatState.alignment.map { $0 == .right })
        action("Justify", .justify, active: state.formatState.alignment.map { $0 == .justified })
        Divider()
        action("Increase indent", .indent)
        action("Decrease indent", .outdent)
        Menu("First-line indent") {
            measurements({ .spacing(.firstLineIndent, $0) }, values: [0, 12, 18, 24, 36, 48], current: state.formatState.firstLineIndent, prompt: "First-line indent", range: 0...300)
        }
        Menu("Paragraph indent") {
            measurements({ .spacing(.paragraphIndent, $0) }, values: [0, 12, 18, 24, 36, 48], current: state.formatState.paragraphIndent, prompt: "Paragraph indent", range: 0...300)
        }
        Menu("Line spacing") {
            measurements({ .spacing(.lineSpacing, $0) }, values: [0, 2, 4, 6, 8, 12, 18], current: state.formatState.lineSpacing, prompt: "Line spacing", range: 0...100)
        }
        Menu("Space before") {
            measurements({ .spacing(.spacingBefore, $0) }, values: [0, 4, 6, 8, 12, 18, 24], current: state.formatState.spacingBefore, prompt: "Space before paragraph", range: 0...200)
        }
        Menu("Space after") {
            measurements({ .spacing(.spacingAfter, $0) }, values: [0, 4, 6, 8, 12, 18, 24], current: state.formatState.spacingAfter, prompt: "Space after paragraph", range: 0...200)
        }
    }

    private func measurements(_ command: @escaping (Double) -> RichCommand, values: [Int], current: CGFloat?, prompt: String, range: ClosedRange<Double>) -> some View {
        Group {
            ForEach(values, id: \.self) { value in
                action("\(value) pt", command(Double(value)), active: current.map { abs($0 - CGFloat(value)) < 0.01 })
            }
            Button("Other…") {
                let alert = NSAlert()
                alert.messageText = prompt
                alert.informativeText = "Enter a value from \(range.lowerBound.formatted()) to \(range.upperBound.formatted()) points."
                let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
                field.stringValue = current.map { Double($0).formatted() } ?? ""
                alert.accessoryView = field
                alert.addButton(withTitle: "Apply")
                alert.addButton(withTitle: "Cancel")
                alert.window.initialFirstResponder = field
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                guard let value = Double(field.stringValue.replacingOccurrences(of: ",", with: ".")), range.contains(value) else {
                    state.error = "Enter a value within the allowed range."
                    return
                }
                apply(command(value))
            }
        }
    }

    private func action(_ title: String, _ command: RichCommand, active: Bool? = false) -> some View {
        Button { apply(command) } label: {
            if active == true { Label(title, systemImage: "checkmark") }
            else if active == nil { Label(title, systemImage: "minus") }
            else { Text(title) }
        }
    }

    private func apply(_ command: RichCommand) {
        guard let document = state.current, document.format == .rtf else { return }
        state.editor.format(command, document: document)
    }
}

struct RichTableMenu: View {
    @ObservedObject var state: AppState
    var shortcut = false

    private var canInsert: Bool {
        !state.inRichTable && state.selection.length == 0 && state.formatState.list == "none"
    }

    var body: some View {
        Group {
            if shortcut { Button("Insert Table…") { state.richTable(.insert) }.keyboardShortcut("t", modifiers: [.command, .option]) }
            else { Button("Insert Table…") { state.richTable(.insert) } }
            Menu("Paste as Table") {
                Button("Use First Row as Headers") { state.richTable(.paste) }
                Button("Generate Column Headers") { state.richTable(.pasteGenerated) }
            }
        }.disabled(!canInsert)
        Divider()
        Group {
            Button("Insert Row Above") { state.richTable(.rowAbove) }
            Button("Insert Row Below") { state.richTable(.rowBelow) }
            Button("Insert Column Before") { state.richTable(.columnBefore) }
            Button("Insert Column After") { state.richTable(.columnAfter) }
            Divider()
            Button("Format Header Row") { state.richTable(.header) }
            Menu("Align Column") {
                Button("Left") { state.richTable(.left) }
                Button("Center") { state.richTable(.center) }
                Button("Right") { state.richTable(.right) }
            }
            Divider()
            Button("Delete Row") { state.richTable(.deleteRow) }
            Button("Delete Column") { state.richTable(.deleteColumn) }
            Button("Delete Table") { state.richTable(.deleteTable) }
            Divider()
            Button("Exit Table") { state.richTable(.exit) }
        }.disabled(!state.inRichTable)
    }
}

struct RichToolbar: View {
    @ObservedObject var state: AppState
    let document: WritingDocument

    private var formatting: RichFormatMenu { RichFormatMenu(state: state) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(compact: false)
            row(compact: true)
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
        .controlSize(.small)
    }

    private func row(compact: Bool) -> some View {
        HStack(spacing: 5) {
            Menu { formatting.styles } label: {
                Text(styleTitle).lineLimit(1)
            }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Paragraph style").help("Paragraph style")
            Menu { formatting.sizes } label: {
                Text(state.formatState.fontSize.map { Double($0).formatted(.number.precision(.fractionLength(0...1))) } ?? "Mixed")
                    .monospacedDigit()
            }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Font size").help("Font size in points")
            icon("Bold", "bold", .bold, marked: state.formatState.bold, help: "Bold · ⌘B")
            icon("Italic", "italic", .italic, marked: state.formatState.italic, help: "Italic · ⌘I")
            icon("Underline", "underline", .underline, marked: state.formatState.underline, help: "Underline · ⌘U")
            if !compact {
                Menu { formatting.paragraphs } label: {
                    Image(systemName: "paragraphsign").frame(width: 16)
                }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Paragraph formatting").help("Paragraph formatting")
                icon("Bullets", "list.bullet", .bullet, marked: state.formatState.list.map { $0 == "bullet" }).disabled(state.inRichTable)
                icon("Numbering", "list.number", .number, marked: state.formatState.list.map { $0 == "number" }).disabled(state.inRichTable)
            }
            Menu { RichTableMenu(state: state) } label: {
                if compact { Image(systemName: "tablecells") }
                else { Text("Table") }
            }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Table").help("Table actions · ⌥⌘T")
            Spacer(minLength: 0)
            Menu { formatting } label: { Image(systemName: "ellipsis").frame(width: 20, height: 26) }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("More formatting options").help("More formatting options")
            Button { state.showHistory = true } label: {
                Image(systemName: "clock.arrow.circlepath").frame(width: 26, height: 26)
            }.help("Revision history").accessibilityLabel("Revision history")
        }
    }

    private var styleTitle: String {
        switch state.formatState.heading {
        case "body": return "Body"
        case "heading1": return "Heading 1"
        case "heading2": return "Heading 2"
        case "heading3": return "Heading 3"
        default: return "Mixed"
        }
    }

    private func icon(_ title: String, _ symbol: String, _ command: RichCommand, marked: Bool?, help: String? = nil) -> some View {
        Button { state.editor.format(command, document: document) } label: {
            Image(systemName: symbol)
                .frame(width: 26, height: 26)
                .foregroundStyle(marked == true ? Palette.teal : Color.secondary)
                .background(marked == true ? Palette.teal.opacity(0.15) : marked == nil ? Color.secondary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .overlay(alignment: .bottom) {
                    if marked == nil { Capsule().fill(Color.secondary).frame(width: 8, height: 2).padding(.bottom, 2) }
                }
        }
        .accessibilityLabel(title)
        .accessibilityValue(marked == nil ? "Mixed" : marked == true ? "On" : "Off")
        .help(help ?? title)
    }
}
