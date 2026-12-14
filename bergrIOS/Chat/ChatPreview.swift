import HerdrKit
import SwiftUI
import UIKit

#if DEBUG
/// The chat with sample content and no machine behind it (`-bergr.chatPreview YES`).
struct ChatPreviewScreen: View {
    @State private var feed = ChatFeed()
    @State private var model = TerminalScreenModel(theme: TerminalTheme.current(.dark, light: "", dark: ""))

    var body: some View {
        if UserDefaults.standard.bool(forKey: "bergr.imageViewerPreview"), let image = Self.sampleImage {
            ImageViewer(image: image)
        } else {
            chat
        }
    }

    /// A wide sample picture, bigger than the screen, for the viewer preview.
    private static let sampleImage: UIImage? = {
        let size = CGSize(width: 1600, height: 1000)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.systemIndigo.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            UIColor.systemOrange.setFill()
            for i in 0..<8 { ctx.fill(CGRect(x: CGFloat(i) * 200 + 20, y: 20, width: 160, height: 960)) }
            UIColor.white.setFill(); ctx.cgContext.fillEllipse(in: CGRect(x: 650, y: 350, width: 300, height: 300))
        }
    }()

    private var chat: some View {
        NavigationStack {
            ChatView(feed: feed, agent: .claude, terminal: nil, model: model,
                     previewWorking: UserDefaults.standard.bool(forKey: "bergr.chatPreviewWorking"))
                .navigationTitle("web-app")
                .navigationSubtitle("Claude")
                .navigationBarTitleDisplayMode(.inline)
        }
        .onAppear {
            feed.loadSample()
            if UserDefaults.standard.bool(forKey: "bergr.previewAsyncQuestion") {
                feed.loadItems([])
                feed.applyDemo(["t": "question", "id": "preview-question", "title": "Which file should I update?",
                                "options": [], "async": true, "group": "preview", "index": 0, "count": 1])
            }
            if UserDefaults.standard.bool(forKey: "bergr.previewClaudeQuestions") { FakeClaudeQuestions.start(feed: feed, model: model) }
            // `-bergr.chatPreviewShort YES`: a conversation shorter than the screen.
            if UserDefaults.standard.bool(forKey: "bergr.chatPreviewShort") {
                feed.loadItems(Array(feed.items.prefix(2)))
            }
        }
        // `-bergr.stress <turns>`: the stress conversation and its live updates, for profiling.
        .task {
            let turns = UserDefaults.standard.integer(forKey: "bergr.stress")
            if turns > 0 { await feed.runStress(turns: turns) }
        }
        // `-bergr.chatPreviewLive YES`: usage keeps arriving, as from a working Codex.
        .task {
            guard UserDefaults.standard.bool(forKey: "bergr.chatPreviewLive") else { return }
            var used = 70_000
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                used += 137
                feed.loadEvents(feed.items.isEmpty ? [] : [], keepItems: true,
                                extra: [["t": "usage", "model": "claude-opus-5-5", "used": used, "limit": 200_000]])
            }
        }
    }
}

/// `-bergr.previewClaudeQuestions YES` (with chatPreviewLive): two of Claude's questions asked
/// together, behind a made-up terminal that takes 0.6 s to show the next question and drops keys
/// meanwhile, as a busy one can. Submitting shows "Answers sent: …" with what each got.
@MainActor enum FakeClaudeQuestions {
    static let questions: [(title: String, header: String, options: [String])] = [
        ("What should your Wrapped feel like?", "Feel", ["Your terminal, as art (Recommended)", "Printed year-in-review", "Cinematic motion piece"]),
        ("Should it use your real prompt text on the cards?", "Your words", ["Yes, quote me", "Numbers only"]),
    ]

    static func screen(_ i: Int) -> [String] {
        let rule = String(repeating: "─", count: 50)
        let q = questions[i]
        return [rule, " ☐ \(q.header)", "", q.title, ""]
            + q.options.enumerated().map { n, o in (n == 0 ? "❯ " : "  ") + "\(n + 1). \(o)" }
            + ["  \(q.options.count + 1). Type something.", rule, "  \(q.options.count + 2). Chat about this", "",
               "Enter to select · ↑/↓ to navigate · Esc to cancel"]
    }

    static func start(feed: ChatFeed, model: TerminalScreenModel) {
        feed.loadItems([])
        for (i, q) in questions.enumerated() {
            feed.applyDemo(["t": "question", "id": "toolu_fake-q\(i)", "title": q.title, "options": q.options,
                            "header": q.header, "keys": true, "group": "toolu_fake", "index": i, "count": questions.count])
        }
        var at = 0, busy = false
        var answers: [String] = []
        model.showFakeScreen(screen(0))
        model.fakeInput = { data in
            let key = String(decoding: data, as: UTF8.self)
            guard !busy else { return }
            if at == questions.count {
                guard key == "\r" else { return }
                for (i, q) in questions.enumerated() {
                    feed.applyDemo(["t": "question", "id": "toolu_fake-q\(i)", "title": q.title, "options": q.options,
                                    "header": q.header, "keys": true, "group": "toolu_fake", "index": i,
                                    "count": questions.count, "answer": answers[i]])
                }
                feed.applyDemo(["t": "msg", "id": "fake-sent", "role": "assistant",
                                "text": "Answers sent: " + answers.joined(separator: " · ")])
                model.showFakeScreen(["❯ "])
                return
            }
            guard let n = Int(key), questions[at].options.indices.contains(n - 1) else { return }
            answers.append(questions[at].options[n - 1])
            at += 1
            busy = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(600))
                busy = false
                model.showFakeScreen(at < questions.count ? screen(at)
                    : ["Review your answers", "", "Ready to submit your answers?", "", "❯ 1. Submit answers", "  2. Cancel"])
            }
        }
    }
}
#endif
