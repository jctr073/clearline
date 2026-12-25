import AppKit
import SwiftUI
import ClearlineCore

/// State for the Reviews screen: saved reviews, the active request, and accepting a result.
@MainActor
final class ReviewDesk: ObservableObject {
    struct Running: Equatable {
        let reviewID: UUID
        /// Nil while drafting every question.
        let questionID: String?
    }
    @Published private(set) var library = ReviewLibrary()
    @Published private(set) var ready = false
    @Published private(set) var running: Running?
    @Published private(set) var received = 0
    @Published var error: String?
    weak var state: AppState?
    /// Overridden only by tests.
    var makeProvider: ((String) throws -> any StructuredProvider)?
    private let store: ReviewStore
    private var task: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var operation = UUID()
    private var purgeOnSave = false

    init(store: ReviewStore) { self.store = store }

    var current: Review? { library.reviews.first { $0.id == library.selectedID } }
    var recent: [Review] { library.reviews.sorted { $0.modified > $1.modified } }
    var model: String { library.model ?? state?.preferences.model ?? "" }
    var effort: String {
        let saved = library.model == nil ? state?.preferences.effort : library.effort
        return ModelCapability.capability(for: model).validatedEffort(saved ?? "")
    }

    // MARK: Saving

    func load() async {
        do {
            let loaded = try await store.load()
            library = loaded.0; ready = true
            if loaded.recovered { error = "Your reviews were recovered from the last backup. The most recent changes may be missing." }
        } catch { self.error = "Could not open your reviews: \(error.localizedDescription)" }
    }
    private func scheduleSave() {
        guard ready else { return }
        saveTask?.cancel()
        saveTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(250))
                try await save()
            } catch is CancellationError {} catch { self.error = "Could not save your reviews: \(error.localizedDescription)" }
        }
    }
    private func save() async throws {
        let purge = purgeOnSave
        // A deletion that happens while this save is running asks for its own purge.
        purgeOnSave = false
        do { try await store.save(library, purgeBackup: purge) }
        catch { purgeOnSave = purgeOnSave || purge; throw error }
    }
    func flush() async throws {
        guard ready else { return }
        saveTask?.cancel()
        try await save()
    }

    // MARK: Editing

    func open() {
        state?.showReviews = true
        if ready && current == nil {
            if let latest = recent.first { select(latest.id) } else { newReview() }
        }
    }
    func newReview() {
        guard ready else { return }
        // Reuse a review that has nothing in it yet.
        if let blank = library.reviews.first(where: { $0.subject.isEmpty && $0.notes.isEmpty && $0.guidance.isEmpty && $0.answers.isEmpty }) {
            library.selectedID = blank.id
        } else {
            let review = Review()
            library.reviews.append(review); library.selectedID = review.id
        }
        error = nil; scheduleSave()
    }
    func select(_ id: UUID) { library.selectedID = id; error = nil; scheduleSave() }
    func delete(_ id: UUID) {
        if running?.reviewID == id { cancel() }
        library.reviews.removeAll { $0.id == id }
        purgeOnSave = true
        if library.selectedID == id {
            library.selectedID = recent.first?.id
            if library.selectedID == nil { newReview() }
        }
        scheduleSave()
    }
    func update(_ change: (inout Review) -> Void) {
        guard let id = library.selectedID else { return }
        update(id, change)
    }
    private func update(_ id: UUID, _ change: (inout Review) -> Void) {
        guard ready, let index = library.reviews.firstIndex(where: { $0.id == id }) else { return }
        change(&library.reviews[index])
        library.reviews[index].modified = Date()
        scheduleSave()
    }
    func toggle(_ choice: ReviewChoice, in answer: ReviewAnswer) {
        var edited = answer
        if edited.values.contains(where: { $0.id == choice.id }) { edited.values.removeAll { $0.id == choice.id } }
        else { edited.values.append(ReviewValue(id: choice.id)) }
        update { $0.edit(edited) }
    }
    func setModel(_ id: String) {
        let effort = ModelCapability.capability(for: id).validatedEffort(self.effort)
        library.model = id; library.effort = effort; scheduleSave()
    }
    func setEffort(_ effort: String) {
        library.model = model
        library.effort = ModelCapability.capability(for: model).validatedEffort(effort); scheduleSave()
    }

    // MARK: Drafting

    var modelAvailable: Bool { state?.availableModels.contains { $0.id == model } == true }
    var canDraft: Bool {
        guard let review = current else { return false }
        return ready && running == nil && modelAvailable && !review.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    func draft() {
        guard canDraft, let review = current else { return }
        run(review, adjustment: nil)
    }
    func adjust(_ answer: ReviewAnswer, instruction: String) {
        let instruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canDraft, let review = current, !instruction.isEmpty, !answer.comment.isEmpty else { return }
        run(review, adjustment: .init(answer: answer, instruction: instruction))
    }
    func cancel() { operation = UUID(); task?.cancel(); task = nil; running = nil }
    private func run(_ review: Review, adjustment: ReviewRequest.Adjustment?) {
        guard let state else { return }
        error = nil; received = 0
        let model = model, vendor = AIVendor.serving(model), operation = UUID()
        self.operation = operation
        do {
            let configuration = try ReviewRequest.configuration(model: model, effort: effort, preferences: state.preferences)
            let request = ReviewRequest(review: review, adjustment: adjustment, preferences: state.preferences, configuration: configuration)
            let provider: any StructuredProvider
            if let makeProvider { provider = try makeProvider(model) } else { provider = try state.makeNativeProvider(model: model) }
            running = Running(reviewID: review.id, questionID: adjustment?.answer.questionID)
            task = Task {
                do {
                    let answers = try await provider.draft(request) { [weak self] count in await self?.receive(count, operation: operation) }
                    guard self.operation == operation else { return }
                    update(review.id) { saved in
                        if adjustment != nil { answers.forEach { saved.applyAdjustment($0) } } else { saved.apply(answers) }
                    }
                    running = nil
                } catch {
                    guard self.operation == operation else { return }
                    running = nil
                    if !(error is CancellationError) { self.error = ProviderError.message(for: error, vendor: vendor) }
                }
            }
        } catch { self.error = ProviderError.message(for: error, vendor: vendor) }
    }
    private func receive(_ count: Int, operation: UUID) { if self.operation == operation { received = count } }

    // MARK: Accepting

    var canAccept: Bool { running == nil && current?.sections.isEmpty == false }
    func copy(_ answer: ReviewAnswer) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(answer.comment, forType: .string)
    }
    func acceptIntoNewDocument() {
        guard canAccept, let review = current, let state, state.canLeaveEditor() else { return }
        do {
            let content = Self.richText(review.sections, textSize: state.preferences.textSize)
            let data = try RichContent.encode(content)
            state.newDocument(text: content.string, title: review.documentTitle, format: .rtf, richText: data)
        } catch { self.error = error.localizedDescription }
    }
    func appendToCurrentDocument() {
        guard canAccept, let review = current, let state, let document = state.current else { return }
        do {
            try state.append(review.plainText(markdown: document.format == .md), to: document.id, explanation: "", actionName: "Append review")
            state.showReviews = false
        } catch { state.showReviews = true; self.error = error.localizedDescription }
    }
    static func richText(_ sections: [Review.Section], textSize: Double) -> NSAttributedString {
        let body = RichContent.body(textSize), output = NSMutableAttributedString()
        // Matches the toolbar's Heading 3 preset.
        let heading = body.merging([.font: NSFont.boldSystemFont(ofSize: 22)]) { $1 }
        for (index, section) in sections.enumerated() {
            if index > 0 { output.append(NSAttributedString(string: "\n", attributes: body)) }
            output.append(NSAttributedString(string: section.title + "\n", attributes: heading))
            let text = [section.values, section.comment].compactMap { $0 }.joined(separator: "\n")
            output.append(NSAttributedString(string: text, attributes: body))
        }
        return output
    }
}
