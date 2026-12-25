import XCTest
import AppKit
import SwiftUI
@testable import ClearlineCore
@testable import ClearlineApp

@MainActor
final class ReviewDeskTests: XCTestCase {
    private var directory: URL!
    override func setUp() async throws { directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func makeState(_ provider: FakeProvider = FakeProvider()) async -> AppState {
        let state = AppState(directory: directory, autoload: false)
        state.ready = true; state.preferences.model = "gpt-5.5"; state.preferences.effort = "low"
        state.availableModels = ModelCapability.available(["gpt-5.5", "gemini-4-argon"])
        await state.reviews.load()
        state.reviews.makeProvider = { _ in provider }
        state.reviews.open()
        state.reviews.update { $0.subject = "Dana"; $0.notes = "Dana led the migration." }
        return state
    }
    private func finish(_ desk: ReviewDesk) async throws {
        for _ in 0..<200 where desk.running != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(desk.running)
    }
    private func attachEditor(_ state: AppState, _ document: WritingDocument) throws -> (NSHostingView<NativeEditor>, NSTextView) {
        state.library.documents = [document]; state.library.selectedID = document.id
        let host = NSHostingView(rootView: NativeEditor(state: state, document: document))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 400); host.layoutSubtreeIfNeeded()
        return (host, try XCTUnwrap(state.editor.textView))
    }

    func testDraftThenAdjustOneAnswerAndStepBack() async throws {
        let state = await makeState(), desk = state.reviews
        desk.draft(); XCTAssertNotNil(desk.running); try await finish(desk)
        XCTAssertNil(desk.error)
        let answer = try XCTUnwrap(desk.current?.answer(to: "peer.strengths"))
        XCTAssertEqual(answer.comment, "Draft of peer.strengths")
        desk.toggle(ReviewChoice.culturalValues[4], in: answer)
        desk.adjust(try XCTUnwrap(desk.current?.answer(to: "peer.strengths")), instruction: "Shorter"); try await finish(desk)
        XCTAssertEqual(desk.current?.answer(to: "peer.strengths")?.comment, "Adjusted peer.strengths")
        XCTAssertEqual(desk.current?.answer(to: "peer.strengths")?.values.map(\.id), ["hustle", "lead"])
        XCTAssertEqual(desk.current?.answer(to: "peer.opportunities")?.comment, "Draft of peer.opportunities")
        desk.update { $0.stepBack("peer.strengths") }
        XCTAssertEqual(desk.current?.answer(to: "peer.strengths")?.comment, "Draft of peer.strengths")
    }
    func testFailedOrCancelledDraftKeepsTheCurrentAnswers() async throws {
        let provider = FakeProvider(), state = await makeState(provider), desk = state.reviews
        desk.draft(); try await finish(desk)
        let before = desk.current?.answers
        provider.failure = .rateLimit
        desk.draft(); try await finish(desk)
        XCTAssertEqual(desk.current?.answers, before); XCTAssertEqual(desk.error, ProviderError.rateLimit.description(for: .openAI))
        provider.failure = nil
        desk.draft(); desk.cancel(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(desk.current?.answers, before); XCTAssertNil(desk.running)
        XCTAssertFalse(try XCTUnwrap(desk.current).canStepBack("peer.strengths"))
    }
    func testDraftNeedsNotesAndAnAvailableModel() async {
        let state = await makeState(), desk = state.reviews
        XCTAssertTrue(desk.canDraft)
        desk.update { $0.notes = " " }; XCTAssertFalse(desk.canDraft)
        desk.update { $0.notes = "Notes" }; desk.setModel("gpt-missing"); XCTAssertFalse(desk.canDraft)
    }
    func testReviewModelIsRememberedWithoutChangingTheAppChoice() async throws {
        let state = await makeState(), desk = state.reviews
        XCTAssertEqual(desk.model, "gpt-5.5"); XCTAssertEqual(desk.effort, "low")
        desk.setEffort("xhigh"); desk.setModel("gemini-4-argon")
        XCTAssertEqual(desk.effort, "medium", "An unsupported effort becomes the model's default")
        desk.setEffort("high"); try await desk.flush()
        XCTAssertEqual(state.preferences.model, "gpt-5.5"); XCTAssertEqual(state.preferences.effort, "low")
        let reopened = ReviewDesk(store: ReviewStore(directory: directory)); await reopened.load()
        XCTAssertEqual(reopened.model, "gemini-4-argon"); XCTAssertEqual(reopened.effort, "high")
        XCTAssertEqual(reopened.current?.notes, "Dana led the migration.")
    }
    func testAcceptIntoNewFormattedDocument() async throws {
        let state = await makeState(), desk = state.reviews
        XCTAssertFalse(desk.canAccept)
        desk.draft(); try await finish(desk); desk.acceptIntoNewDocument()
        let document = try XCTUnwrap(state.current)
        XCTAssertFalse(state.showReviews); XCTAssertEqual(document.title, "Peer review: Dana"); XCTAssertEqual(document.format, .rtf)
        XCTAssertTrue(document.text.hasPrefix("What are your peer’s strengths?\nCultural values: Hustle\nDraft of peer.strengths\n"))
        let content = try RichContent.decode(try XCTUnwrap(document.richText), expected: document.text)
        XCTAssertEqual((content.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize, 22)
        XCTAssertNotNil(desk.current?.answer(to: "peer.strengths"), "Accepting keeps the review")
    }
    func testAppendGoesThroughTheHiddenEditorAndCanBeUndone() async throws {
        let state = await makeState(), desk = state.reviews
        desk.draft(); try await finish(desk)
        let document = WritingDocument(text: "Existing", format: .md)
        let (host, view) = try attachEditor(state, document)
        XCTAssertTrue(view.enclosingScrollView?.isHidden == true)
        XCTAssertFalse(state.activeUndoManager === view.undoManager)
        desk.appendToCurrentDocument()
        XCTAssertNil(desk.error); XCTAssertFalse(state.showReviews)
        XCTAssertTrue(view.string.hasPrefix("Existing\n\n### What are your peer’s strengths?\n\nCultural values: Hustle\n\nDraft of peer.strengths\n\n### Where"))
        XCTAssertEqual(state.current?.text, view.string)
        view.undoManager?.undo(); XCTAssertEqual(view.string, "Existing")
        withExtendedLifetime(host) {}
    }
    func testFailedAppendStaysInReviews() async throws {
        let state = await makeState(), desk = state.reviews
        desk.draft(); try await finish(desk)
        let (host, view) = try attachEditor(state, WritingDocument(text: "Existing", format: .md))
        view.string = "Changed elsewhere"; desk.appendToCurrentDocument()
        XCTAssertTrue(state.showReviews); XCTAssertNotNil(desk.error); XCTAssertEqual(view.string, "Changed elsewhere")
        withExtendedLifetime(host) {}
    }
    func testOpeningADocumentLeavesReviews() async {
        let state = await makeState(), document = WritingDocument(text: "a")
        state.library.documents = [document]; state.library.selectedID = document.id
        state.select(document.id); XCTAssertFalse(state.showReviews)
    }
    func testDeletedReviewLeavesNoCopyOnDisk() async throws {
        let state = await makeState(), desk = state.reviews
        try await desk.flush(); try await desk.flush()
        desk.delete(try XCTUnwrap(desk.current?.id)); try await desk.flush()
        XCTAssertEqual(desk.current?.notes, "")
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("Dana"), url.lastPathComponent)
        }
    }
    func testUnreadableReviewsAreNeverOverwritten() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("reviews.json"), newer = Data(#"{"schema":2}"#.utf8)
        try newer.write(to: file)
        let desk = ReviewDesk(store: ReviewStore(directory: directory)); await desk.load()
        XCTAssertFalse(desk.ready); XCTAssertNotNil(desk.error)
        desk.newReview(); XCTAssertNil(desk.current); try await desk.flush()
        XCTAssertEqual(try Data(contentsOf: file), newer)
    }
    func testScreenLaysOutAtTheMinimumWindowSize() async throws {
        let state = await makeState(), desk = state.reviews
        let document = WritingDocument(title: "Open document", text: "Behind the screen", format: .rtf)
        state.library.documents = [document]; state.library.selectedID = document.id
        desk.draft(); try await finish(desk)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let host = NSHostingView(rootView: WorkspaceView(state: state))
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(x: 0, y: 0, width: 960, height: 640); host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, 960)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: bitmap)
            if let folder = ProcessInfo.processInfo.environment["CLEARLINE_CAPTURE_DIR"] {
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("reviews-\(appearance == .aqua ? "light" : "dark").png"))
            }
        }
    }
}

private final class FakeProvider: StructuredProvider, @unchecked Sendable {
    var failure: ProviderError?
    func complete(_ request: StructuredRequest, progress: @escaping @Sendable (Int) async -> Void) async throws -> Data {
        await progress(10)
        try await Task.sleep(for: .milliseconds(20))
        if let failure { throw failure }
        let adjusting = request.input.contains("current_comment")
        let ids = ReviewQuestion.peer.map(\.id).filter { request.instructions.contains("Question ID: \($0)") }
        return try JSONSerialization.data(withJSONObject: ["answers": ids.map {
            ["question_id": $0, "values": [["id": "hustle", "evidence": "led the migration"]], "comment": "\(adjusting ? "Adjusted" : "Draft of") \($0)", "missing": ["The impact of the migration"]] as [String: Any]
        }])
    }
}
