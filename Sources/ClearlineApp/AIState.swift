import AppKit
import SwiftUI
import ClearlineCore

@MainActor
final class AISession: ObservableObject, Identifiable {
    let id = UUID()
    let original: String
    let documentID: UUID?
    let revision: Int?
    let range: UTF16Range
    let external: ExternalSelection?
    @Published var action: WritingAction
    @Published var instructions = ""
    @Published var model: String
    @Published var effort: String
    @Published var selectionNotice = ""
    @Published var result: WritingResult?
    @Published var warnings: [String] = []
    @Published var diff: [DiffToken] = []
    @Published var error: String?
    @Published var running = false
    @Published var received = 0
    @Published var effective = ""
    @Published var stale = false
    @Published var applied = false
    private var task: Task<Void, Never>?
    private var generation = UUID()
    init(original: String, documentID: UUID?, revision: Int?, range: UTF16Range, action: WritingAction? = nil, preferences: WritingPreferences, external: ExternalSelection? = nil) {
        self.original = original; self.documentID = documentID; self.revision = revision; self.range = range; self.action = action ?? preferences.writingAction
        self.model = preferences.model; self.effort = ModelCapability.capability(for: preferences.model).validatedEffort(preferences.effort); self.external = external
    }
    func changeModel(_ id: String) {
        model = id
        let capability = ModelCapability.capability(for: id)
        let normalized = capability.validatedEffort(effort)
        if normalized != effort { selectionNotice = normalized.isEmpty ? capability.reasoningDescription : "Reasoning changed to \(normalized), a supported setting for \(id)." }
        effort = normalized
    }
    func cancel() { generation = UUID(); task?.cancel(); task = nil; running = false }
    func run(state: AppState) {
        cancel()
        let operation = UUID(); generation = operation
        let previous = result?.text
        result = nil; diff = []; warnings = []; error = nil; received = 0; applied = false
        let capturedAction = action
        do {
            guard state.availableModels.contains(where: { $0.id == model }) else { throw ProviderError.unavailableModel }
            let config = try RequestConfiguration(model: model, effort: effort, maxOutputTokens: state.preferences.maxOutputTokens, timeout: state.preferences.timeoutSeconds)
            let request = WritingRequest(action: capturedAction, text: original, instructions: instructions, previous: previous, preferences: state.preferences, configuration: config)
            let vendor = AIVendor.serving(config.model)
            let provider = try state.makeProvider(model: config.model)
            effective = "\(config.model) · \(config.effort ?? "API-default reasoning") · \(vendor.cloudLabel)"
            running = true
            task = Task { [self] in
                do {
                    let result = try await provider.perform(request) { [weak self] count in await self?.receiveProgress(count, operation: operation) }
                    try Task.checkCancellation()
                    if capturedAction == .analyze {
                        let source = WritingDocument(text: original, revision: revision ?? 0)
                        _ = try result.suggestions(for: source)
                    }
                    let checks = await Task.detached(priority: .utility) {
                        (TextDiff.tokens(before: self.original, after: result.text), PreservationCheck.warnings(before: self.original, after: result.text, preferences: request.preferences))
                    }.value
                    guard generation == operation else { return }
                    self.result = result; self.diff = checks.0; self.warnings = result.warnings + (capturedAction.analysisOnly ? [] : checks.1)
                    running = false
                    if let documentID { stale = state.current?.id != documentID || state.current?.revision != revision }
                } catch is CancellationError { if generation == operation { running = false } }
                catch { if generation == operation { self.error = ProviderError.message(for: error, vendor: vendor); running = false } }
            }
        } catch { self.error = ProviderError.message(for: error, vendor: AIVendor.serving(model)) }
    }
    private func receiveProgress(_ count: Int, operation: UUID) { if generation == operation { received = count } }
    var isReadOnlyCapture: Bool { external?.canReplace == false }
    func canAppendToWorkspace(state: AppState) -> Bool {
        isReadOnlyCapture && state.canAppend
    }
    func appendToWorkspace(state: AppState, documentID: UUID) {
        guard let result, !running, !applied, isReadOnlyCapture else { return }
        do {
            try state.append(result.text, to: documentID, explanation: result.explanation, actionName: "Append proposal")
            applied = true
        } catch { self.error = error.localizedDescription }
    }
    func unsafeReplacement(in state: AppState) -> Bool {
        guard external == nil, !action.analysisOnly, let result,
              let document = state.current, document.format == .rtf, document.id == documentID,
              document.revision == revision else { return false }
        return !state.editor.permitsReplacement(range.nsRange, with: result.text, in: document)
    }

    func apply(state: AppState) {
        guard let result, !running, !applied else { return }
        do {
            if let external {
                guard external.canReplace, !action.analysisOnly else { throw CrossAppError.notWritable }
                guard let controller = state.crossApp else { throw CrossAppError.changed }
                try controller.replace(external, with: result.text)
            } else {
                guard let document = state.current, document.id == documentID, document.revision == revision else { stale = true; throw EditError.stale }
                if action == .analyze {
                    let source = WritingDocument(text: original, revision: document.revision)
                    let edits = try result.suggestions(for: source).map { item -> Suggestion in
                        var moved = item; moved.range.location += range.location; return moved
                    }
                    state.suggestions = state.editor.safeSuggestions(state.suggestions + edits, in: document)
                } else if action == .voice {
                    state.preferences.voiceProfile = result.explanation; state.preferencesChanged()
                } else {
                    guard !unsafeReplacement(in: state) else { throw RichTextError.structure }
                    let edit = Suggestion(revision: document.revision, category: .clarity, rule: "openai.rewrite", original: original, replacement: result.text, explanation: result.explanation, range: range, optional: true)
                    try EditEngine.validate(edit, in: document); state.recordRevision(document, force: true); try state.editor.apply([edit], document: document)
                }
            }
            applied = true
        } catch { self.error = error.localizedDescription }
    }
    func copy() { guard let result else { return }; NSPasteboard.general.clearContents(); NSPasteboard.general.setString(result.text, forType: .string) }
}

extension AppState {
    /// The open document matches the editor and can take text at its end.
    var canAppend: Bool {
        guard let document = current, editor.documentID == document.id, let view = editor.textView else { return false }
        return view.isEditable && view.string == document.text && !view.hasMarkedText()
    }
    /// Adds text as new paragraphs at the end of the open document, as one undoable change.
    func append(_ text: String, to documentID: UUID, explanation: String, actionName: String) throws {
        guard canAppend, let document = current, document.id == documentID else { throw EditError.stale }
        let separator = document.text.isEmpty || document.text.hasSuffix("\n\n") ? "" : document.text.hasSuffix("\n") ? "\n" : "\n\n"
        let edit = Suggestion(revision: document.revision, category: .clarity, rule: "openai.append", original: "", replacement: separator + text, explanation: explanation, range: UTF16Range(document.text.utf16.count, 0), optional: true)
        try EditEngine.validate(edit, in: document)
        recordRevision(document, force: true)
        try editor.apply([edit], document: document)
        editor.textView?.undoManager?.setActionName(actionName)
    }
    func setWritingAction(_ action: WritingAction, session: AISession) {
        session.action = action
        preferences.writingAction = action
        preferencesChanged(reanalyze: false)
    }
    func setWritingModel(_ model: String, session: AISession) {
        session.changeModel(model)
        preferences.model = session.model
        preferences.effort = session.effort
        preferencesChanged(reanalyze: false)
    }
    func setWritingEffort(_ effort: String, session: AISession) {
        session.effort = ModelCapability.capability(for: session.model).validatedEffort(effort)
        preferences.model = session.model
        preferences.effort = session.effort
        preferencesChanged(reanalyze: false)
    }
    func setShowWritingChanges(_ show: Bool) {
        preferences.showWritingChanges = show
        preferencesChanged(reanalyze: false)
    }
    /// Routes a request to the vendor that serves `model`, using that vendor's key.
    func makeProvider(model: String) throws -> any WritingProvider {
        // The Agents SDK runtime is OpenAI-only.
        if AIVendor.serving(model) == .openAI && preferences.useAgentService {
            guard let key = try KeychainCredential.read(.openAI) else { throw ProviderError.missingKey }
            return AgentProcessProvider(key: key, onUsage: usageReport)
        }
        return try makeNativeProvider(model: model)
    }
    private var usageReport: @Sendable (String, TokenUsage) async -> Void {
        { [weak self] model, usage in await self?.recordUsage(model: model, usage: usage) }
    }
    /// Reviews always use this: the Agents SDK runtime supports only the writing tools' result format.
    func makeNativeProvider(model: String) throws -> any WritingProvider & StructuredProvider {
        let vendor = AIVendor.serving(model)
        guard let key = try KeychainCredential.read(vendor) else { throw ProviderError.missingKey }
        switch vendor {
        case .gemini: return GeminiProvider(key: key, onUsage: usageReport)
        case .openAI: return OpenAIProvider(key: key, onUsage: usageReport)
        }
    }
    /// Loads models from every vendor with a key. One vendor failing keeps the other's models.
    func refreshModels() async {
        vendorKeys = Set(AIVendor.allCases.filter { (try? KeychainCredential.read($0)) != nil })
        guard hasKey else { availableModels = []; modelStatus = "Connect OpenAI or Gemini to load available models."; return }
        modelStatus = "Loading available models…"
        var models: [ModelCapability] = [], notes: [String] = []
        for vendor in AIVendor.allCases where vendorKeys.contains(vendor) {
            do {
                guard let key = try KeychainCredential.read(vendor) else { continue }
                let found = vendor == .gemini ? try await GeminiProvider(key: key).models() : try await OpenAIProvider(key: key).models()
                models += found
                let count = ModelCapability.writingModels(from: found).count, more = ModelCapability.otherWritingModels(from: found).count
                notes.append("\(vendor.displayName): \(count + more == 0 ? "no matching writing models" : "\(count) recommended, \(more) more").")
            } catch { notes.append("\(vendor.displayName): \(ProviderError.message(for: error, vendor: vendor))") }
        }
        availableModels = models
        modelStatus = notes.joined(separator: " ")
        if !availableModels.contains(where: { $0.id == preferences.model }) { modelStatus += " Choose an available model; your saved choice has not been changed." }
    }
    func startAI(_ action: WritingAction? = nil, wholeDocument: Bool = false, paragraph: Bool = false) {
        guard let session = makeWritingSession(action, selection: selection, wholeDocument: wholeDocument, paragraph: paragraph) else { return }
        aiSession?.cancel()
        aiSession = session
    }
    func makeWritingSession(_ action: WritingAction? = nil, selection: NSRange, wholeDocument: Bool = false, paragraph: Bool = false) -> AISession? {
        guard let document = current, selection.location != NSNotFound,
              selection.location <= document.text.utf16.count,
              selection.length <= document.text.utf16.count - selection.location else { return nil }
        let range = paragraph ? UTF16Range((document.text as NSString).paragraphRange(for: selection)) : !wholeDocument && selection.length > 0 ? UTF16Range(selection) : UTF16Range(0, document.text.utf16.count)
        guard let source = try? EditEngine.substring(document.text, range: range) else { return nil }
        return AISession(original: source, documentID: document.id, revision: document.revision, range: range, action: action, preferences: preferences)
    }
    func analyzeCloud(_ document: WritingDocument, generation: UUID) async {
        guard current?.id == document.id, current?.revision == document.revision, !paused else { return }
        do {
            guard availableModels.contains(where: { $0.id == preferences.model }) else { return }
            let configuration = try RequestConfiguration(model: preferences.model, effort: preferences.effort, maxOutputTokens: preferences.maxOutputTokens, timeout: preferences.timeoutSeconds)
            let request = WritingRequest(action: .analyze, text: document.text, instructions: "Offer only clear, useful improvements.", preferences: preferences, configuration: configuration)
            status = "Checking · \(AIVendor.serving(configuration.model).cloudLabel)"
            let result = try await makeProvider(model: configuration.model).perform(request) { _ in }
            try Task.checkCancellation()
            guard current?.id == document.id, current?.revision == document.revision, !paused else { return }
            let proposals = try result.suggestions(for: document).filter { issue in
                !LocalRules.protectedRanges(document.text, preferences: preferences).contains { NSIntersectionRange($0, issue.range.nsRange).length > 0 }
            }
            suggestions = editor.safeSuggestions(suggestions + proposals, in: document); status = "Ready"
        } catch is CancellationError {} catch { status = "Cloud unavailable"; self.error = ProviderError.message(for: error, vendor: AIVendor.serving(preferences.model)) }
    }
}
