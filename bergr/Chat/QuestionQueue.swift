import Foundation

/// Claude's questions asked together (one AskUserQuestion) are answered in the terminal one at a
/// time, in its order, but the cards can be tapped in any order and faster than the terminal moves
/// on. Picks wait here until the terminal shows their question; then its number is typed.
nonisolated enum QuestionQueue {
    struct Question: Equatable {
        let id: String
        let title: String
        let options: [String]
        /// The card's pick, if tapped.
        var pick: String?
        /// Its number was typed into the terminal.
        var sent = false
    }

    enum Step: Equatable {
        /// Type this number: it answers the question with this id.
        case type(Int, id: String)
        /// The review screen, every question answered: Return submits.
        case submit
        /// Nothing to do until the screen or the picks change.
        case wait
    }

    /// What to press next, for what the terminal shows now.
    static func next(screen: [String], questions: [Question]) -> Step {
        if AnswerParser.isSubmitReview(screen) {
            return questions.allSatisfy(\.sent) ? .submit : .wait
        }
        guard let shown = shownQuestion(screen: screen, questions: questions),
              let pick = shown.pick, !shown.sent,
              let at = shown.options.firstIndex(of: pick), at < 9 else { return .wait }
        return .type(at + 1, id: shown.id)
    }

    /// The question the terminal is asking: the first one not typed yet whose options are the
    /// menu's (by label; Claude can wrap or shorten a long one), preferring one whose title shows.
    static func shownQuestion(screen: [String], questions: [Question]) -> Question? {
        let menu = AnswerParser.choices(in: Array(screen.suffix(40)))
        guard !menu.isEmpty else { return nil }
        let matching = questions.filter { q in
            q.options.indices.allSatisfy { i in
                menu.contains { $0.number == i + 1 && same($0.label, q.options[i]) }
            }
        }
        let text = words(screen.joined(separator: " "))
        // Its title on screen decides (two questions can share options): the one shown furthest,
        // as "…for staging?" and "…for production?" share their start. One already typed means
        // the terminal hasn't moved on yet.
        // Two words in a row are enough, or the whole title when it's shorter ("Continue?").
        let scored = matching.map { q -> (Question, Int, Bool) in
            let title = words(q.title), n = shownWords(of: title, in: text)
            return (q, n, n >= min(2, title.count) && n > 0)
        }
        if let best = scored.max(by: { $0.1 < $1.1 }), best.2,
           scored.filter({ $0.1 == best.1 }).count == 1 {
            return best.0.sent ? nil : best.0
        }
        // Titles show but don't say which one: wait rather than answer the wrong question.
        if matching.count > 1, scored.contains(where: \.2) { return nil }
        return matching.first { !$0.sent }
    }

    private static func words(_ s: String) -> [String] {
        s.split { $0.isWhitespace || "│┃|".contains($0) }.map(String.init)
    }

    /// How many of the title's first words show on screen, in a row.
    private static func shownWords(of title: [String], in text: [String]) -> Int {
        let line = " " + text.joined(separator: " ") + " "
        var n = 0
        while n < title.count, line.contains(" " + title[0...n].joined(separator: " ")) { n += 1 }
        return n
    }

    private static func same(_ shown: String, _ option: String) -> Bool {
        let a = shown.lowercased(), b = option.lowercased()
        let n = min(18, b.count)
        return a.hasPrefix(String(b.prefix(n))) || b.hasPrefix(String(a.prefix(n)))
    }
}
