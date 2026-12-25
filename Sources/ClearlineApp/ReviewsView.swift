import SwiftUI
import ClearlineCore

struct ReviewsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var desk: ReviewDesk
    @State private var deleting = false
    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let error = desk.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.vertical, 10)
                Divider()
            }
            if let review = desk.current {
                HStack(spacing: 0) {
                    inputs(review).frame(minWidth: 300, maxWidth: .infinity)
                    Divider()
                    preview(review).frame(minWidth: 380, maxWidth: .infinity)
                }.id(review.id)
            } else { Spacer() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Palette.paper)
        .alert("Delete this review?", isPresented: $deleting) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { if let id = desk.current?.id { desk.delete(id) } }
        } message: { Text("The notes, draft and earlier versions will be deleted, including recovery copies. Documents you accepted this review into are kept. This cannot be undone.") }
    }

    private var header: some View {
        HStack(spacing: 8) {
            ForEach(ReviewKind.allCases) { kind in
                let selected = kind == desk.current?.kind
                Button(kind.isAvailable ? kind.displayName : "\(kind.displayName) (later)") {}
                    .buttonStyle(.plain).font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(selected ? Palette.teal.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .foregroundStyle(selected ? Palette.teal : .secondary).disabled(!kind.isAvailable).fixedSize()
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 4)
            WritingModelPicker(available: state.availableModels, selection: Binding(get: { desk.model }, set: { desk.setModel($0) }))
                .labelsHidden().frame(maxWidth: 190).help("Model for reviews")
            if !ModelCapability.capability(for: desk.model).efforts.isEmpty {
                ReasoningEffortPicker(model: desk.model, selection: Binding(get: { desk.effort }, set: { desk.setEffort($0) }))
                    .labelsHidden().frame(maxWidth: 110).help("Reasoning effort for reviews. Higher effort can increase response time and cost.")
            }
            Menu {
                Button("New review") { desk.newReview() }
                Divider()
                ForEach(desk.recent) { review in
                    Button { desk.select(review.id) } label: {
                        Text("\(review.displayName) · \(review.modified.formatted(date: .abbreviated, time: .omitted))")
                        if review.id == desk.current?.id { Image(systemName: "checkmark") }
                    }
                }
                Divider()
                Button("Delete this review…", role: .destructive) { deleting = true }.disabled(desk.current == nil)
            } label: { Label("Reviews", systemImage: "folder") }.fixedSize().disabled(!desk.ready)
        }.disabled(desk.running != nil).padding(.horizontal, 24).frame(height: 59)
    }

    private func binding<Value>(_ path: WritableKeyPath<Review, Value>, _ review: Review) -> Binding<Value> {
        Binding(get: { desk.current?[keyPath: path] ?? review[keyPath: path] }, set: { value in desk.update { $0[keyPath: path] = value } })
    }

    private func inputs(_ review: Review) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                label("Reviewing")
                TextField("Name and role", text: binding(\.subject, review)).textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    label("Notes"); Spacer()
                    Text("\(review.notes.count.formatted()) of \(state.preferences.maxInputCharacters.formatted()) characters").font(.system(size: 10))
                        .foregroundStyle(review.notes.count > state.preferences.maxInputCharacters ? Color.red : .secondary)
                }
                editor(binding(\.notes, review), prompt: "Paste everything you have, in any order: events, messages, results.", name: "Notes").frame(minHeight: 140)
            }
            VStack(alignment: .leading, spacing: 6) {
                label("Guidance (optional)")
                editor(binding(\.guidance, review), prompt: "Focus on the migration, keep it warm.", name: "Guidance").frame(height: 72)
            }
            VStack(alignment: .leading, spacing: 6) {
                label("Structure")
                HStack(spacing: 6) {
                    ForEach(ReviewStructure.allCases) { structure in
                        let selected = review.structure == structure
                        Button { desk.update { $0.structure = structure } } label: {
                            Text(structure.displayName).font(.system(size: 12, weight: selected ? .semibold : .regular)).padding(.horizontal, 14).padding(.vertical, 6)
                                .background(selected ? Palette.teal.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(selected ? Palette.teal : Color.primary.opacity(0.15)))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(selected ? Palette.teal : .primary).accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                Text(review.structure == .sbi ? "Situation, behavior, then impact." : "Whatever order suits your notes.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            draftControls(review)
        }.disabled(desk.running != nil && desk.running?.reviewID == review.id).padding(24)
            .overlay(alignment: .bottomLeading) { if desk.running != nil { progress.padding(24).background(Palette.paper) } }
    }
    private var progress: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(desk.received > 0 ? "Writing… \(desk.received) characters" : "Thinking…").font(.caption)
            Spacer()
            Button("Cancel") { desk.cancel() }
        }
    }
    @ViewBuilder private func draftControls(_ review: Review) -> some View {
        let vendor = AIVendor.serving(desk.model)
        VStack(alignment: .leading, spacing: 8) {
            Text("Drafting sends the name, notes and guidance to \(vendor.displayName), along with your writing style settings.\(vendor == .gemini ? " On Gemini’s free tier, Google may use them to improve its products." : "")")
                .font(.system(size: 11)).foregroundStyle(.primary.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
            if !state.hasKey {
                HStack { Text("Connect an OpenAI or Gemini key to draft reviews.").font(.caption); Spacer(); Button("Open Settings") { state.showSettings = true } }
            } else if !desk.modelAvailable {
                Text("This model isn’t available. Choose another above, or refresh models in Settings.").font(.caption).foregroundStyle(.orange)
            }
            Button { desk.draft() } label: { Text(review.answers.isEmpty ? "Draft review" : "Redraft review").foregroundStyle(desk.canDraft ? Palette.onAccent : .secondary) }.buttonStyle(.borderedProminent).disabled(!desk.canDraft)
                .help(review.answers.isEmpty ? "" : "Replaces both answers. You can go back to the earlier version of each.")
        }
    }

    private func preview(_ review: Review) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    label("Preview")
                    ForEach(review.kind.questions) { question in
                        if let answer = review.answer(to: question.id) {
                            ReviewAnswerCard(desk: desk, review: review, question: question, answer: answer)
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(question.title).font(.system(size: 13, weight: .semibold))
                                Text(question.help).font(.system(size: 11)).foregroundStyle(.secondary).lineSpacing(3)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(16).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.12)))
                        }
                    }
                }.padding(24)
            }
            Divider()
            VStack(alignment: .trailing, spacing: 10) {
                Text("Check every claim before you submit.").font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    if let document = state.current {
                        Button("Add to open document") { desk.appendToCurrentDocument() }.fixedSize().help("Adds the review to the end of \(document.title.isEmpty ? "Untitled" : document.title)")
                    }
                    Button { desk.acceptIntoNewDocument() } label: { Text("Accept into new document").foregroundStyle(desk.canAccept ? Palette.onAccent : .secondary) }.fixedSize().buttonStyle(.borderedProminent)
                }
            }.disabled(!desk.canAccept).padding(.horizontal, 10).padding(.vertical, 16)
        }
    }
    private func label(_ text: String) -> some View { Text(text).font(.system(size: 12, weight: .semibold)) }
    private func editor(_ text: Binding<String>, prompt: String, name: String) -> some View {
        TextEditor(text: text).font(.system(size: 13)).scrollContentBackground(.hidden).padding(8)
            .overlay(alignment: .topLeading) {
                if text.wrappedValue.isEmpty { Text(prompt).font(.system(size: 13)).foregroundStyle(.tertiary).padding(.horizontal, 13).padding(.vertical, 8).allowsHitTesting(false).accessibilityHidden(true) }
            }
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1)))
            .accessibilityLabel(name)
    }
}

private struct ReviewAnswerCard: View {
    @ObservedObject var desk: ReviewDesk
    let review: Review
    let question: ReviewQuestion
    let answer: ReviewAnswer
    @State private var instruction = ""
    private static let adjustments = [("Shorter", "Make it shorter. Keep the strongest example."),
                                      ("Warmer", "Make the tone warmer without adding praise the notes don't support."),
                                      ("More direct", "Make it more direct. Remove hedging and filler.")]
    private var latest: ReviewAnswer { desk.current?.answer(to: question.id) ?? answer }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                Text(question.title).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if desk.running?.reviewID == review.id, desk.running?.questionID == question.id { ProgressView().controlSize(.small) }
                if review.canStepBack(question.id) {
                    Button { desk.update { $0.stepBack(question.id) } } label: { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.plain).help("Go back to the earlier version").accessibilityLabel("Go back to the earlier version")
                }
                Button("Copy") { desk.copy(latest) }.controlSize(.small).disabled(answer.comment.isEmpty).help("Copy this comment")
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(question.choices) { choice in
                    let selected = answer.values.contains { $0.id == choice.id }
                    Button { desk.toggle(choice, in: latest) } label: {
                        Label(choice.name, systemImage: selected ? "checkmark.circle.fill" : "circle").font(.system(size: 11)).lineLimit(1)
                    }.buttonStyle(.plain).foregroundStyle(selected ? Palette.teal : .secondary).help(choice.detail)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            ForEach(answer.values) { value in
                if let choice = question.choices.first(where: { $0.id == value.id }) {
                    Text(value.evidence.isEmpty ? "\(choice.name): no quote from your notes" : "\(choice.name): “\(value.evidence)”")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            // The hidden text gives the editor the height of its contents.
            Text(answer.comment + " ").font(.system(size: 13)).lineSpacing(4).padding(.horizontal, 5).padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading).hidden()
                .overlay {
                    TextEditor(text: Binding(get: { latest.comment }, set: { text in
                        var edited = latest
                        guard edited.comment != text else { return }
                        edited.comment = text; desk.update { $0.edit(edited) }
                    })).font(.system(size: 13)).lineSpacing(4).scrollContentBackground(.hidden).scrollDisabled(true).padding(.vertical, 8)
                        .accessibilityLabel("Comment for \(question.title)")
                }
                .background(Palette.paper, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12)))
            let gaps = answer.missing, numbers = ReviewCheck.unsupportedNumbers(in: answer.comment, notes: review.notes)
            if !gaps.isEmpty || !numbers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(gaps.enumerated()), id: \.offset) { _, gap in Label("Missing: \(gap)", systemImage: "questionmark.circle") }
                    if !numbers.isEmpty { Label("Not in your notes: \(numbers.joined(separator: ", "))", systemImage: "exclamationmark.triangle") }
                }.font(.system(size: 11)).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10).background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(Self.adjustments, id: \.0) { name, text in Button(name) { desk.adjust(latest, instruction: text) }.controlSize(.small).fixedSize() }
                }
                HStack(spacing: 6) {
                    TextField("Or say what to change", text: $instruction).textFieldStyle(.roundedBorder).onSubmit(send)
                    Button("Adjust", action: send).fixedSize().disabled(instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.disabled(!desk.canDraft || answer.comment.isEmpty)
        }.padding(16).background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.12))).disabled(desk.running != nil)
    }
    private func send() {
        guard desk.canDraft, !answer.comment.isEmpty else { return }
        desk.adjust(latest, instruction: instruction); instruction = ""
    }
}
