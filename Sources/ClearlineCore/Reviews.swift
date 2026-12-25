import Foundation

/// The kinds of professional review Clearline plans to support. A kind without
/// questions is planned but cannot be drafted yet.
public enum ReviewKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case peer, personal = "self", manager
    public var id: String { rawValue }
    public var displayName: String {
        switch self { case .peer: return "Peer"; case .personal: return "Self"; case .manager: return "Manager" }
    }
    public var questions: [ReviewQuestion] { self == .peer ? ReviewQuestion.peer : [] }
    public var isAvailable: Bool { !questions.isEmpty }
}

public enum ReviewStructure: String, Codable, CaseIterable, Identifiable, Sendable {
    case sbi, freeform
    public var id: String { rawValue }
    public var displayName: String { self == .sbi ? "SBI" : "Freeform" }
}

public struct ReviewChoice: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let detail: String
    public var label: String { "\(name) - \(detail)" }
    public static let culturalValues: [ReviewChoice] = [
        .init(id: "communication", name: "Effective communication", detail: "We are clear, concise, and quick to respond."),
        .init(id: "learn", name: "Learn-it-all", detail: "We are always willing to learn and get better."),
        .init(id: "hustle", name: "Hustle", detail: "We are creative and unrelenting, always finding a way."),
        .init(id: "accountability", name: "Accountability", detail: "We act in the company’s best interest and meet commitments."),
        .init(id: "lead", name: "Lead at all levels", detail: "We are hands-on and set a clear vision.")
    ]
}

/// One question on the review form. IDs are saved with answers, so keep them stable
/// when the wording changes.
public struct ReviewQuestion: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let help: String
    public let choices: [ReviewChoice]
    /// Added to the prompt after the form's own help text.
    let drafting: String
    public static let peer: [ReviewQuestion] = [
        .init(id: "peer.strengths", title: "What are your peer’s strengths?",
              help: "Identify 1–2 strengths they should continue. Describe specific situations, what they did, and the resulting impact. Select the relevant cultural values and support each with observed behavior.",
              choices: ReviewChoice.culturalValues,
              drafting: "Choose the best-supported strengths. Do not add criticism."),
        .init(id: "peer.opportunities", title: "Where are their opportunities to improve or amplify their impact?",
              help: "Identify 1–2 opportunities for continued growth. Describe an observed behavior and its impact, then explain what they could do differently or build on. Select the relevant cultural values and provide specific, actionable guidance.",
              choices: ReviewChoice.culturalValues,
              drafting: "End each opportunity with a specific, actionable suggestion. The suggestion may be yours, worded as advice, but the behavior and impact must come from the notes. Be direct and respectful, and describe behavior, not character. An opportunity can build on a strength; never invent a weakness.")
    ]
}

public struct ReviewValue: Codable, Equatable, Identifiable, Sendable {
    /// A `ReviewChoice` ID.
    public var id: String
    /// Words quoted from the notes. Empty when no supporting quote was found or the user picked the value.
    public var evidence: String
    public init(id: String, evidence: String = "") { self.id = id; self.evidence = evidence }
}

public struct ReviewAnswer: Codable, Equatable, Sendable {
    public var questionID: String
    public var values: [ReviewValue]
    public var comment: String
    /// What the notes did not supply, such as the impact of an event.
    public var missing: [String]
    public init(questionID: String, values: [ReviewValue] = [], comment: String = "", missing: [String] = []) {
        self.questionID = questionID; self.values = values; self.comment = comment; self.missing = missing
    }
}

public struct Review: Codable, Equatable, Identifiable, Sendable {
    public static let maxEarlierAnswers = 10
    public var id: UUID
    public var kind: ReviewKind
    public var subject: String
    public var notes: String
    public var guidance: String
    public var structure: ReviewStructure
    public private(set) var answers: [ReviewAnswer]
    /// Replaced answers by question ID, oldest first.
    public private(set) var earlier: [String: [ReviewAnswer]]
    public var modified: Date
    public init(kind: ReviewKind = .peer, subject: String = "", notes: String = "", guidance: String = "", structure: ReviewStructure = .sbi) {
        id = UUID(); self.kind = kind; self.subject = subject; self.notes = notes; self.guidance = guidance
        self.structure = structure; answers = []; earlier = [:]; modified = Date()
    }
    public func answer(to questionID: String) -> ReviewAnswer? { answers.first { $0.questionID == questionID } }
    /// Replaces answers with a new draft, keeping what was there as an earlier version.
    public mutating func apply(_ draft: [ReviewAnswer]) {
        for answer in draft {
            if let current = self.answer(to: answer.questionID), current != answer {
                earlier[answer.questionID] = Array(((earlier[answer.questionID] ?? []) + [current]).suffix(Self.maxEarlierAnswers))
            }
            set(answer)
        }
    }
    /// Applies an adjusted comment. The user's value selection is theirs, so it stays.
    public mutating func applyAdjustment(_ answer: ReviewAnswer) {
        var adjusted = answer
        if let current = self.answer(to: answer.questionID) { adjusted.values = current.values }
        apply([adjusted])
    }
    /// Saves a direct edit without creating a version for every keystroke.
    public mutating func edit(_ answer: ReviewAnswer) { set(answer) }
    public func canStepBack(_ questionID: String) -> Bool { earlier[questionID]?.isEmpty == false }
    public mutating func stepBack(_ questionID: String) {
        guard let previous = earlier[questionID]?.popLast() else { return }
        set(previous)
    }
    private mutating func set(_ answer: ReviewAnswer) {
        if let index = answers.firstIndex(where: { $0.questionID == answer.questionID }) { answers[index] = answer }
        else { answers.append(answer) }
        modified = Date()
    }
}

public struct ReviewLibrary: Codable, Equatable, Sendable {
    public var schema = 1
    public var reviews: [Review] = []
    public var selectedID: UUID?
    /// The model and effort last chosen for reviews. Nil follows the app-wide choice.
    public var model: String?
    public var effort: String?
    public init() {}
}

public extension Review {
    /// One answered question, ready to place in a document.
    struct Section: Equatable, Sendable {
        public let title: String
        public let values: String?
        public let comment: String
    }
    var displayName: String {
        let name = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Untitled review" : name
    }
    var documentTitle: String {
        let name = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(kind.displayName) review" + (name.isEmpty ? "" : ": \(name)")
    }
    /// Answers with a comment, in form order.
    var sections: [Section] {
        kind.questions.compactMap { question in
            guard let answer = answer(to: question.id) else { return nil }
            let comment = answer.comment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !comment.isEmpty else { return nil }
            let names = question.choices.filter { choice in answer.values.contains { $0.id == choice.id } }.map(\.name)
            return Section(title: question.title, values: names.isEmpty ? nil : "Cultural values: " + names.joined(separator: ", "), comment: comment)
        }
    }
    func plainText(markdown: Bool) -> String {
        sections.map { section in
            [(markdown ? "### " : "") + section.title, section.values, section.comment].compactMap { $0 }.joined(separator: "\n\n")
        }.joined(separator: "\n\n")
    }
}
