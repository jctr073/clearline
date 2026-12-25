import XCTest
@testable import ClearlineCore

final class ReviewTests: XCTestCase {
    private let notes = "During the March outage Dana wrote hourly updates.\nDana  shipped the billing fix in 3 days."
    override func setUp() { ReviewFixture.responseData = Data() }

    func request(structure: ReviewStructure = .sbi, adjustment: ReviewRequest.Adjustment? = nil, model: String = "gpt-5.5",
                 effort: String = "low", preferences: WritingPreferences = .init(), kind: ReviewKind = .peer, notes: String? = nil) throws -> ReviewRequest {
        let review = Review(kind: kind, subject: "Dana, engineer", notes: notes ?? self.notes, guidance: "Keep it warm", structure: structure)
        return ReviewRequest(review: review, adjustment: adjustment, preferences: preferences,
                             configuration: try ReviewRequest.configuration(model: model, effort: effort, preferences: preferences))
    }
    func answer(_ question: String, values: [[String: String]] = [], comment: String = "A comment.", missing: [String] = []) -> [String: Any] {
        ["question_id": question, "values": values, "comment": comment, "missing": missing]
    }
    func draft(_ answers: [[String: Any]]) throws -> Data { try JSONSerialization.data(withJSONObject: ["answers": answers]) }
    var complete: [[String: Any]] {
        [answer("peer.opportunities", comment: "", missing: ["No growth areas in the notes"]),
         answer("peer.strengths", values: [["id": "communication", "evidence": "dana wrote hourly updates"]])]
    }

    // MARK: Form

    func testOnlyPeerReviewsAreAvailable() {
        XCTAssertEqual(ReviewKind.allCases.filter(\.isAvailable), [.peer])
        XCTAssertEqual(ReviewKind.peer.questions.map(\.id), ["peer.strengths", "peer.opportunities"])
        XCTAssertTrue(ReviewKind.peer.questions.allSatisfy { $0.choices.count == 5 })
        XCTAssertEqual(Review().structure, .sbi)
    }

    // MARK: Request

    func testBothVendorsReceiveTheReviewPromptAndSchema() throws {
        let structured = try ReviewPrompt.request(for: request())
        let openAI = try XCTUnwrap(JSONSerialization.jsonObject(with: OpenAIWire.body(structured)) as? [String: Any])
        let format = try XCTUnwrap((openAI["text"] as? [String: Any])?["format"] as? [String: Any])
        XCTAssertEqual(format["name"] as? String, "clearline_review")
        XCTAssertEqual(format["strict"] as? Bool, true)
        XCTAssertEqual(openAI["store"] as? Bool, false)
        XCTAssertEqual(openAI["max_output_tokens"] as? Int, 8192)
        let gemini = try XCTUnwrap(JSONSerialization.jsonObject(with: GeminiWire.body(structured)) as? [String: Any])
        let schema = (gemini["generationConfig"] as? [String: Any])?["responseJsonSchema"] as? NSDictionary
        XCTAssertEqual(schema, format["schema"] as? NSDictionary)
        let system = ((gemini["systemInstruction"] as? [String: Any])?["parts"] as? [[String: String]])?.first?["text"]
        XCTAssertEqual(system, openAI["instructions"] as? String)
    }
    func testNotesStayInTheInputAndOutOfTheInstructions() throws {
        let structured = try ReviewPrompt.request(for: request())
        XCTAssertFalse(structured.instructions.contains("outage Dana"))
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(structured.input.utf8)) as? [String: String])
        XCTAssertEqual(input, ["notes": notes, "guidance": "Keep it warm", "reviewing": "Dana, engineer"])
    }
    func testStructureChoiceChangesThePrompt() throws {
        let sbi = try ReviewPrompt.request(for: request()).instructions
        let freeform = try ReviewPrompt.request(for: request(structure: .freeform)).instructions
        XCTAssertTrue(sbi.contains("Situation, Behavior, Impact"))
        XCTAssertFalse(freeform.contains("Situation, Behavior, Impact"))
    }
    func testReviewsNeedNotesAnAvailableKindAndRoom() throws {
        XCTAssertThrowsError(try ReviewPrompt.request(for: request(notes: " \n")))
        XCTAssertThrowsError(try ReviewPrompt.request(for: request(kind: .manager)))
        var preferences = WritingPreferences(); preferences.maxInputCharacters = 50
        XCTAssertThrowsError(try ReviewPrompt.request(for: request(preferences: preferences))) { XCTAssertEqual($0 as? ProviderError, .tooLarge) }
    }
    func testReviewLimitsNeverLowerTheUsersOwn() throws {
        var preferences = WritingPreferences(); preferences.maxOutputTokens = 12000; preferences.timeoutSeconds = 240
        let configuration = try ReviewRequest.configuration(model: "gpt-5.5", effort: "low", preferences: preferences)
        XCTAssertEqual(configuration.maxOutputTokens, 12000); XCTAssertEqual(configuration.timeout, 240)
        XCTAssertThrowsError(try ReviewRequest.configuration(model: "gpt-5.5", effort: "max", preferences: preferences))
    }
    func testAdjustmentCoversOneQuestionAndSendsTheCurrentComment() throws {
        let adjusting = try request(adjustment: .init(answer: .init(questionID: "peer.strengths", comment: "My edited comment."), instruction: "Shorter"))
        XCTAssertEqual(adjusting.questions.map(\.id), ["peer.strengths"])
        let structured = try ReviewPrompt.request(for: adjusting)
        XCTAssertFalse(structured.instructions.contains("peer.opportunities"))
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(structured.input.utf8)) as? [String: String])
        XCTAssertEqual(input["current_comment"], "My edited comment."); XCTAssertEqual(input["adjustment"], "Shorter")
        XCTAssertNoThrow(try ReviewPrompt.parse(draft([answer("peer.strengths")]), for: adjusting))
        XCTAssertThrowsError(try ReviewPrompt.parse(draft([answer("peer.opportunities")]), for: adjusting))
    }

    // MARK: Draft

    func testDraftReturnsInFormOrderAndKeepsGaps() throws {
        let answers = try ReviewPrompt.parse(draft(complete), for: request())
        XCTAssertEqual(answers.map(\.questionID), ["peer.strengths", "peer.opportunities"])
        XCTAssertEqual(answers[0].values, [ReviewValue(id: "communication", evidence: "dana wrote hourly updates")])
        XCTAssertEqual(answers[1].missing, ["No growth areas in the notes"])
    }
    func testEvidenceThatIsNotInTheNotesIsRemoved() throws {
        var answers = complete
        answers[1] = answer("peer.strengths", values: [["id": "hustle", "evidence": "Dana saved the company"], ["id": "accountability", "evidence": "Dana shipped the billing fix"]])
        let parsed = try ReviewPrompt.parse(draft(answers), for: request())
        XCTAssertEqual(parsed[0].values, [ReviewValue(id: "hustle"), ReviewValue(id: "accountability", evidence: "Dana shipped the billing fix")])
    }
    func testInvalidDraftsAreRejected() throws {
        let request = try request(), strengths = answer("peer.strengths"), growth = answer("peer.opportunities")
        let invalid = [[strengths], [strengths, strengths], [strengths, growth, growth], [strengths, answer("peer.other")],
                       [strengths, answer("peer.opportunities", comment: " ")],
                       [strengths, answer("peer.opportunities", values: [["id": "speed", "evidence": ""]])],
                       [strengths, answer("peer.opportunities", values: [["id": "lead", "evidence": ""], ["id": "lead", "evidence": ""]])]]
        for answers in invalid {
            XCTAssertThrowsError(try ReviewPrompt.parse(draft(answers), for: request)) { XCTAssertEqual($0 as? ProviderError, .malformed) }
        }
        XCTAssertThrowsError(try ReviewPrompt.parse(Data("{}".utf8), for: request))
    }
    func testNumbersMissingFromTheNotesAreReportedOnce() {
        XCTAssertEqual(ReviewCheck.unsupportedNumbers(in: "Cut errors 40% in 3 days, then 40% again by 10:30.", notes: notes), ["40", "10:30"])
    }
    func testDraftsThroughBothProviders() async throws {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [ReviewFixture.self]
        let session = URLSession(configuration: configuration), text = String(decoding: try draft(complete), as: UTF8.self)
        let openAI: [String: Any] = ["type": "response.completed", "response": ["status": "completed", "output": [["type": "message", "content": [["type": "output_text", "text": text]]]]]]
        let gemini: [String: Any] = ["candidates": [["content": ["parts": [["text": text]]], "finishReason": "STOP"]]]
        for (event, provider, model) in [(openAI, OpenAIProvider(key: "test-only", session: session) as any StructuredProvider, "gpt-5.5"),
                                         (gemini, GeminiProvider(key: "test-only", session: session), "gemini-4-argon")] {
            ReviewFixture.responseData = Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: event)) + Data("\n\n".utf8)
            let answers = try await provider.draft(request(model: model)) { _ in }
            XCTAssertEqual(answers.map(\.questionID), ["peer.strengths", "peer.opportunities"])
        }
    }

    // MARK: Versions

    func testRedraftKeepsEarlierVersionsAndStepsBack() {
        var review = Review()
        review.apply([.init(questionID: "q", comment: "first")])
        XCTAssertFalse(review.canStepBack("q"))
        review.edit(.init(questionID: "q", comment: "first, edited"))
        XCTAssertFalse(review.canStepBack("q"))
        review.apply([.init(questionID: "q", comment: "second")])
        review.stepBack("q")
        XCTAssertEqual(review.answer(to: "q")?.comment, "first, edited")
        XCTAssertFalse(review.canStepBack("q"))
        for number in 0..<20 { review.apply([.init(questionID: "q", comment: "\(number)")]) }
        XCTAssertEqual(review.earlier["q"]?.count, Review.maxEarlierAnswers)
        XCTAssertEqual(review.earlier["q"]?.last?.comment, "18")
    }
    func testAdjustmentKeepsTheUsersValues() {
        var review = Review()
        review.apply([.init(questionID: "q", values: [.init(id: "lead")], comment: "long")])
        review.applyAdjustment(.init(questionID: "q", values: [.init(id: "hustle")], comment: "short"))
        XCTAssertEqual(review.answer(to: "q"), ReviewAnswer(questionID: "q", values: [.init(id: "lead")], comment: "short"))
    }

    // MARK: Storage

    private func withStore(_ body: (ReviewStore, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(ReviewStore(directory: directory), directory)
    }
    private func library(_ notes: String) -> ReviewLibrary {
        var library = ReviewLibrary(); library.reviews = [Review(notes: notes)]; library.selectedID = library.reviews[0].id
        return library
    }
    func testReviewsRoundTripWithTheirModelChoice() async throws {
        try await withStore { store, _ in
            let empty = try await store.load(); XCTAssertEqual(empty.0, ReviewLibrary())
            var saved = library("private"); saved.model = "gpt-5.5"; saved.effort = "high"
            saved.reviews[0].apply([.init(questionID: "q", comment: "a")]); saved.reviews[0].apply([.init(questionID: "q", comment: "b")])
            try await store.save(saved)
            let loaded = try await store.load()
            XCTAssertEqual(loaded.0, saved); XCTAssertFalse(loaded.recovered)
        }
    }
    func testDamagedReviewsRecoverAndDoNotReplaceTheBackup() async throws {
        try await withStore { store, directory in
            try await store.save(library("before")); try await store.save(library("after"))
            let file = directory.appendingPathComponent("reviews.json"); try Data("broken".utf8).write(to: file)
            let loaded = try await store.load()
            XCTAssertTrue(loaded.recovered); XCTAssertEqual(loaded.0.reviews.first?.notes, "before")
            try await store.save(library("newest")); try Data("broken".utf8).write(to: file)
            let again = try await store.load(); XCTAssertEqual(again.0.reviews.first?.notes, "before")
        }
    }
    func testNewerReviewFormatIsNeverOverwritten() async throws {
        try await withStore { store, directory in
            try await store.save(library("old")); try await store.save(library("old"))
            let file = directory.appendingPathComponent("reviews.json"), newer = Data(#"{"schema":2,"reviews":"changed"}"#.utf8)
            try newer.write(to: file)
            do { _ = try await store.load(); XCTFail("Must reject") } catch { XCTAssertEqual(error as? StoreError, .unsupportedReviews) }
            do { try await store.save(library("lost")); XCTFail("Must reject") } catch { XCTAssertEqual(error as? StoreError, .unsupportedReviews) }
            XCTAssertEqual(try Data(contentsOf: file), newer)
        }
    }
    func testDeletingAReviewRemovesEveryCopy() async throws {
        try await withStore { store, directory in
            try await store.save(library("private")); try await store.save(library("private"))
            let damaged = directory.appendingPathComponent("reviews.damaged-1.json"); try Data("private".utf8).write(to: damaged)
            try await store.save(ReviewLibrary(), purgeBackup: true)
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("private"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: damaged.path))
        }
    }
}

private final class ReviewFixture: URLProtocol {
    static var responseData = Data()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.responseData)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
