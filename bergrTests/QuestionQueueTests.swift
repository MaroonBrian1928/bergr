import Testing
@testable import bergr

/// Two of Claude's questions asked together, answered from their cards faster than the terminal
/// moves from one to the next (the bug: the second number went to the first question's screen,
/// the terminal stayed waiting, and the chat showed the screen-read card instead).
struct QuestionQueueTests {
    typealias Q = QuestionQueue.Question
    static let rule = String(repeating: "─", count: 60)

    static func screen(_ tabs: String, _ title: String, _ options: [String]) -> [String] {
        [rule, tabs, "", title, ""]
            + options.enumerated().map { i, o in (i == 0 ? "❯ " : "  ") + "\(i + 1). \(o)" }
            + ["  \(options.count + 1). Type something.", rule, "  \(options.count + 2). Chat about this", "",
               "Enter to select · ↑/↓ to navigate · Esc to cancel"]
    }

    let feel = Q(id: "t-q0", title: "What should your Wrapped feel like?",
                 options: ["Your terminal, as art (Recommended)", "Printed year-in-review", "Cinematic motion piece"])
    let words = Q(id: "t-q1", title: "Should it use your real prompt text on the cards?",
                  options: ["Yes, quote me", "Numbers only"])
    var first: [String] { Self.screen("←  ☐ Feel  ☐ Your words  ✔ Submit  →", feel.title, feel.options) }
    var second: [String] { Self.screen("←  ☒ Feel  ☐ Your words  ✔ Submit  →", words.title, words.options) }
    let review = [rule, "←  ☒ Feel  ☒ Your words  ✔ Submit  →", "", "Review your answers", "",
                  " ● What should your Wrapped feel like?", "   → Your terminal, as art", "",
                  "Ready to submit your answers?", "", "❯ 1. Submit answers", "  2. Cancel"]

    @Test func picksTheShownQuestion() {
        var a = feel; a.pick = a.options[0]
        #expect(QuestionQueue.next(screen: first, questions: [a, words]) == .type(1, id: "t-q0"))
    }

    @Test func secondPickWaitsUntilTheTerminalMovesOn() {
        var a = feel; a.pick = a.options[0]; a.sent = true
        var b = words; b.pick = "Yes, quote me"
        // Still on the first question: typing "1" now would answer it again.
        #expect(QuestionQueue.next(screen: first, questions: [a, b]) == .wait)
        #expect(QuestionQueue.next(screen: second, questions: [a, b]) == .type(1, id: "t-q1"))
    }

    @Test func submitsOnlyWhenEveryAnswerWentIn() {
        var a = feel; a.pick = a.options[0]; a.sent = true
        var b = words; b.pick = "Numbers only"
        #expect(QuestionQueue.next(screen: review, questions: [a, b]) == .wait)
        b.sent = true
        #expect(QuestionQueue.next(screen: review, questions: [a, b]) == .submit)
    }

    @Test func titleTellsApartQuestionsWithTheSameOptions() {
        let x = Q(id: "g-q0", title: "Ship the iPhone build?", options: ["Yes", "No"], pick: "Yes", sent: true)
        let y = Q(id: "g-q1", title: "Ship the Mac build?", options: ["Yes", "No"], pick: "No")
        let onX = Self.screen("", x.title, x.options), onY = Self.screen("", y.title, y.options)
        #expect(QuestionQueue.next(screen: onX, questions: [x, y]) == .wait)
        #expect(QuestionQueue.next(screen: onY, questions: [x, y]) == .type(2, id: "g-q1"))
    }

    @Test func nothingPickedNothingTyped() {
        #expect(QuestionQueue.next(screen: first, questions: [feel, words]) == .wait)
        #expect(QuestionQueue.next(screen: ["$ "], questions: [feel, words]) == .wait)
    }
}

/// Claude 2.1.348's multi-select questions: a number only toggles a box, → moves on, and the
/// review is just the answers over "❯ 1. Submit answers" / "2. Cancel".
struct MultiSelectQuestionTests {
    typealias Q = QuestionQueue.Question
    static let rule = String(repeating: "─", count: 100)

    static func multi(_ title: String, _ options: [String], checked: Set<Int> = [], tabs: String = "Ask  Audience   Stack   Submit") -> [String] {
        var rows = [rule, "  " + tabs, "", "  " + title]
        for (i, o) in (options + ["Type something else"]).enumerated() {
            rows.append((i == 0 ? "  ❯ " : "    ") + "\(i + 1). [\(checked.contains(i + 1) ? "✔" : " ")] \(o)")
            rows.append("           about \(o)")
        }
        return rows + ["       Next", "", "  ↑/↓ to navigate · ←/→ to switch · space to toggle · esc to cancel"]
    }

    static func single(_ title: String, _ options: [String]) -> [String] {
        var rows = [rule, "  Ask  Audience ✔   Stack   Submit", "", "  " + title]
        for (i, o) in (options + ["Type something else"]).enumerated() {
            rows.append((i == 0 ? "  ❯ " : "    ") + "\(i + 1). \(o)")
        }
        return rows + ["", "  ↑/↓ to navigate · ←/→ to switch · enter to select · esc to cancel"]
    }

    let review = [rule, "  Ask  Audience ✔   Stack ✔   Submit", "", "  Audience:  Makers, Lookers",
                  "  Stack:     Static HTML", "", "  ❯ 1. Submit answers", "    2. Cancel", "",
                  "  ↑/↓ to navigate · ←/→ to switch · enter to select · esc to cancel"]

    var audience: Q { Q(id: "m-q0", title: "Who usually opens a link?", options: ["Makers", "Lookers", "Future me"],
                       pick: "Makers, Lookers", multi: true, picks: ["Makers", "Lookers"]) }
    var stack: Q { Q(id: "m-q1", title: "How should pages be built?", options: ["Static HTML", "Framework"], pick: "Static HTML") }

    @Test func togglesEachPickedBoxThenMovesOn() {
        let a = audience, b = stack
        let opts = a.options
        #expect(QuestionQueue.next(screen: Self.multi(a.title, opts), questions: [a, b]) == .toggle(1))
        #expect(QuestionQueue.next(screen: Self.multi(a.title, opts, checked: [1]), questions: [a, b]) == .toggle(2))
        #expect(QuestionQueue.next(screen: Self.multi(a.title, opts, checked: [1, 2]), questions: [a, b]) == .advance(id: "m-q0"))
        // A box checked that wasn't picked gets unchecked.
        #expect(QuestionQueue.next(screen: Self.multi(a.title, opts, checked: [1, 2, 3]), questions: [a, b]) == .toggle(3))
    }

    @Test func singleSelectAfterMultiTypesItsNumber() {
        var a = audience; a.sent = true
        #expect(QuestionQueue.next(screen: Self.single(stack.title, stack.options), questions: [a, stack]) == .type(1, id: "m-q1"))
    }

    @Test func newReviewScreenSubmits() {
        var a = audience; a.sent = true
        var b = stack; b.sent = true
        #expect(AnswerParser.isSubmitReview(review))
        #expect(QuestionQueue.next(screen: review, questions: [a, b]) == .submit)
    }

    @Test func notPickedYetWaits() {
        var a = audience; a.pick = nil; a.picks = []
        #expect(QuestionQueue.next(screen: Self.multi(a.title, a.options), questions: [a, stack]) == .wait)
    }
}

#if DEBUG && os(iOS)
@MainActor struct FakeQuestionScreenTests {
    @Test func queueReadsTheFakeScreen() {
        let q = FakeClaudeQuestions.questions.enumerated().map { i, q in
            QuestionQueue.Question(id: "toolu_fake-q\(i)", title: q.title, options: q.options, pick: i == 0 ? q.options[1] : nil)
        }
        #expect(AnswerParser.choices(in: FakeClaudeQuestions.screen(0)).count == 5)
        #expect(QuestionQueue.next(screen: FakeClaudeQuestions.screen(0), questions: q) == .type(2, id: "toolu_fake-q0"))
    }
}
#endif

struct QuestionQueueTitleTests {
    @Test func titlesSharingTheirStart() {
        let a = QuestionQueue.Question(id: "e-q0", title: "Which environment should staging use?", options: ["Blue", "Green"], pick: "Blue", sent: true)
        let b = QuestionQueue.Question(id: "e-q1", title: "Which environment should production use?", options: ["Blue", "Green"], pick: "Green")
        let onB = QuestionQueueTests.screen("", "│ Which environment should production", ["Blue", "Green"]) + ["│ use?"]
        #expect(QuestionQueue.next(screen: onB, questions: [a, b]) == .type(2, id: "e-q1"))
        let onA = QuestionQueueTests.screen("", a.title, a.options)
        #expect(QuestionQueue.next(screen: onA, questions: [a, b]) == .wait)
    }

    @Test func oneWordTitleStillCounts() {
        // The first is typed but still on screen: its one-word title must hold the second back.
        let a = QuestionQueue.Question(id: "c-q0", title: "Continue?", options: ["Yes", "No"], pick: "Yes", sent: true)
        let b = QuestionQueue.Question(id: "c-q1", title: "Deploy?", options: ["Yes", "No"], pick: "No")
        #expect(QuestionQueue.next(screen: QuestionQueueTests.screen("", "Continue?", ["Yes", "No"]), questions: [a, b]) == .wait)
        #expect(QuestionQueue.next(screen: QuestionQueueTests.screen("", "Deploy?", ["Yes", "No"]), questions: [a, b]) == .type(2, id: "c-q1"))
    }
}
