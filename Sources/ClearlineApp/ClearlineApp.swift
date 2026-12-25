import SwiftUI
import AppKit
import ClearlineCore

@main
struct ClearlineApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var state = AppState()
    var body: some Scene {
        Window(Brand.name, id: "main") {
            WorkspaceView(state: state).onAppear { delegate.state = state }
        }.defaultSize(width: 1230, height: 830).windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { state.activeUndoManager?.undo() }.keyboardShortcut("z")
                    .disabled(!state.showReviews && state.activeUndoManager?.canUndo != true)
                Button("Redo") { state.activeUndoManager?.redo() }.keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!state.showReviews && state.activeUndoManager?.canRedo != true)
            }
            CommandGroup(after: .pasteboard) {
                Button("Paste and Match Style") {
                    NSApp.sendAction(#selector(NSTextView.pasteAsPlainText(_:)), to: nil, from: nil)
                }.keyboardShortcut("v", modifiers: [.command, .option, .shift])
                    .disabled(state.current?.format != .rtf)
            }
            CommandGroup(replacing: .newItem) {
                Button("New document") { state.newDocument(format: .rtf); showMain() }.keyboardShortcut("n")
                Button("New Markdown Document") { state.newDocument(format: .md); showMain() }
                Button("New Plain Text Document") { state.newDocument(format: .txt); showMain() }
                Button("Reviews") { showMain(); state.reviews.open() }.disabled(!state.ready)
                Button("Import…") { state.importDocument() }.keyboardShortcut("o")
                Button("Export…") { state.exportDocument() }.keyboardShortcut("e", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appSettings) { Button("Settings…") { showMain(); state.showSettings = true }.keyboardShortcut(",") }
            CommandGroup(after: .toolbar) {
                Button(state.isMarkdownPreview ? "Edit Markdown" : "Preview Markdown") { state.showMarkdownPreview.toggle() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(state.current?.format != .md || state.showReviews)
            }
            CommandMenu("Format") {
                RichFormatMenu(state: state, shortcuts: true).disabled(state.current?.format != .rtf || state.showReviews)
            }
            CommandMenu("Table") {
                if state.current?.format == .rtf {
                    RichTableMenu(state: state, shortcut: true).disabled(state.showReviews)
                } else {
                    Button("Insert or Edit Table…") { state.openTable() }
                        .keyboardShortcut("t", modifiers: [.command, .option])
                        .disabled(state.current?.format != .md || state.isMarkdownPreview || state.tableSession != nil || state.showReviews)
                    Menu("Paste as Table") {
                        Button("Use First Row as Headers…") { state.openTable(paste: true) }
                        Button("Generate Column Headers…") { state.openTable(paste: true, firstRowIsHeader: false) }
                    }.disabled(state.current?.format != .md || state.isMarkdownPreview || state.tableSession != nil || state.showReviews)
                }
            }
            CommandMenu("Writing") {
                // These act on the document, which Reviews covers.
                Group {
                    Button("Quick edit…") { (state.editor.textView as? ClearlineTextView)?.quickEdit() }.keyboardShortcut("k")
                        .disabled(state.current == nil || state.isMarkdownPreview)
                    Button("Writing tools…") { state.startAI() }.keyboardShortcut("r", modifiers: [.command, .shift])
                    Button("Rewrite current paragraph…") { state.startAI(.clarity, paragraph: true) }
                    Button("Rewrite entire document…") { state.startAI(.clarity, wholeDocument: true) }
                    Button("Draft from notes…") { state.startAI(.draft) }
                    Button("Summarize document…") { state.startAI(.summarize, wholeDocument: true) }
                    Divider()
                    Button("Next suggestion") { state.nextIssue(1) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    Button("Previous suggestion") { state.nextIssue(-1) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    Button("Accept selected suggestion") { if let issue = state.suggestions.first(where: { $0.id == state.selectedIssue }) { state.accept(issue) } }.keyboardShortcut(.return, modifiers: [.command])
                    Button("Dismiss selected suggestion") { if let issue = state.suggestions.first(where: { $0.id == state.selectedIssue }) { state.dismiss(issue) } }.keyboardShortcut(.delete, modifiers: [.command, .option])
                }.disabled(state.showReviews)
                Divider()
                Button(state.paused ? "Resume checking" : "Pause checking") { state.togglePause() }
            }
        }
        MenuBarExtra(Brand.name, systemImage: "text.alignleft") {
            Button("Open \(Brand.name)") { showMain() }
            Button("New document") { state.newDocument(format: .rtf); showMain() }
            Button("Assist selected text") { state.crossApp?.capture() }
            Divider()
            Button(state.paused ? "Resume checking" : "Pause checking") { state.togglePause() }
            Button("Settings…") { showMain(); state.showSettings = true }
            Divider()
            Button("Quit \(Brand.name)") { NSApplication.shared.terminate(nil) }
        }
    }
    private func showMain() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == Brand.name }) { window.makeKeyAndOrderFront(nil) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var state: AppState?
    func applicationDidFinishLaunching(_ notification: Notification) { NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true) }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state, state.ready else { return .terminateNow }
        Task {
            do { try await state.flush(); sender.reply(toApplicationShouldTerminate: true) }
            catch { state.error = "Could not save before quitting: \(error.localizedDescription)"; sender.reply(toApplicationShouldTerminate: false) }
        }
        return .terminateLater
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { if !flag { sender.windows.first(where: { $0.title == Brand.name })?.makeKeyAndOrderFront(nil) }; return true }
}
