import HerdrKit
import SwiftUI

struct AnswerChoice: Equatable, Sendable {
    let number: Int
    let label: String
    let selected: Bool
    /// The option's description on the lines under it (Claude's questions), if any.
    var detail: String = ""
}

enum ClaudeTranscriptWarning: Equatable {
    case inheritedChildSession
    case savingDisabled

    static func read(_ lines: [String]) -> Self? {
        guard let line = lines.suffix(8).last(where: {
            $0.localizedCaseInsensitiveContains("Transcript saving is off")
        }) else { return nil }
        return line.localizedCaseInsensitiveContains("inherited") ? .inheritedChildSession : .savingDisabled
    }
}

enum AnswerParser {
    /// Claude Code signed out on the machine ("Login expired · Please run /login",
    /// "Not logged in · Run /login"): herdr-core reports it as blocked, but there's no question.
    static func needsLogin(in lines: [String]) -> Bool {
        let tail = lines.filter { !clean($0).isEmpty }.suffix(8)
        for line in tail.reversed() {
            let text = clean(line).lowercased()
            if text.contains("login successful") { return false }
            let notice = text.drop(while: { "└⎿●⏺ ".contains($0) })
            if notice == "login interrupted" || notice.hasPrefix("not logged in")
                || notice.hasPrefix("login expired") || notice.hasPrefix("please run /login")
                || notice.hasPrefix("run /login") {
                return true
            }
            // A new assistant response supersedes an older error in the viewport.
            if text.hasPrefix("● ") || text.hasPrefix("⏺ ") { return false }
        }
        return false
    }

    static func showSignedOut(in lines: [String], status: TerminalStatus?) -> Bool {
        // Claude Code's sign-in (/login): Antigravity signs in with Google and has no /login, so
        // its screen or an "auth" status must not bring up Claude's sign-in card.
        if status?.app == "antigravity" { return false }
        if needsLogin(in: lines) { return true }
        // The host's auth status can lag behind a successful login. Use it only
        // while the terminal hasn't drawn anything we can inspect.
        return status?.kind == "auth" && lines.allSatisfy { $0.allSatisfy(\.isWhitespace) }
    }

    /// Where Claude Code's /login is, from its screen (it shows a method menu first, which the
    /// numbered-choice card answers).
    enum LoginStep: Equatable {
        /// The sign-in link is up and Claude waits for the code from the browser.
        case pasteCode(url: URL?)
        /// Signed in; Enter continues.
        case succeeded
    }

    static func loginStep(in lines: [String]) -> LoginStep? {
        // Only what's at the bottom counts: once Claude is back at its prompt, "Login successful"
        // stays visible higher up for a while and must not keep the card up.
        let filled = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let tail = Array(filled.suffix(6))
        guard let prompt = tail.last(where: { !clean($0).isEmpty }) else { return nil }
        let text = clean(prompt).lowercased()
        if text.hasPrefix("login successful") ||
            (text.hasPrefix("press enter to continue") && tail.contains(where: {
                clean($0).lowercased().hasPrefix("login successful")
            })) {
            return .succeeded
        }
        let codeField = tail.reversed().first { row in
            let field = clean(row).lowercased()
            return field.hasPrefix("paste code here") || field.hasPrefix("paste the code from your browser")
        }
        // The field is on the prompt's own row ("… > ") or, since 2.1.34x, on the row below it
        // (a lone ">"), with "esc to go back" under it.
        guard let codeField, let index = tail.lastIndex(of: codeField) else { return nil }
        let field = clean(codeField).lowercased()
        let after = tail[(index + 1)...].map { clean($0).lowercased() }
        let ownRow = field.hasSuffix(">") || field.hasSuffix(":")
        let rowBelow = after.first(where: { !$0.isEmpty }).map { $0 == ">" || $0.hasPrefix("> ") } ?? false
        guard ownRow || rowBelow,
              after.dropFirst(rowBelow ? 1 : 0).allSatisfy({ hint in
                  hint.isEmpty || hint == ">" || hint.hasPrefix("esc to cancel") || hint.hasPrefix("press esc")
                      || hint.hasPrefix("esc to go back")
              }) else { return nil }
        return .pasteCode(url: signInURL(in: Array(filled.suffix(30))))
    }

    /// The sign-in URL, joined back together where the terminal wrapped it over several rows.
    static func signInURL(in lines: [String]) -> URL? {
        guard let start = lines.firstIndex(where: { $0.contains("https://") }) else { return nil }
        var text = String(lines[start][lines[start].range(of: "https://")!.lowerBound...])
            .trimmingCharacters(in: .whitespaces)
        for line in lines[(start + 1)...] {
            let part = line.trimmingCharacters(in: .whitespaces)
            if part.isEmpty || part.contains(" ") || part.lowercased().hasPrefix("paste") { break }
            text += part
        }
        return URL(string: text)
    }

    /// /login is on screen (its method menu, the code prompt or the success note), whatever
    /// herdr-core says the agent's state is.
    static func inLogin(_ lines: [String]) -> Bool {
        if loginStep(in: lines) != nil || rewindOpen(lines) { return true }
        // The cheap text check first: this runs on every terminal redraw, and parsing choices
        // across the whole screen each keystroke made typing lag.
        return !loginChoices(in: lines).isEmpty
    }

    static func loginChoices(in lines: [String]) -> [AnswerChoice] {
        let recent = Array(lines.suffix(30))
        guard let heading = recent.lastIndex(where: {
            $0.localizedCaseInsensitiveContains("login method")
            || $0.localizedCaseInsensitiveContains("select an account")
        }) else { return [] }
        return choices(in: Array(recent.suffix(from: heading)))
    }

    /// Claude's Rewind menu (Esc twice) is open: "Rewind" … "Esc to cancel".
    static func rewindOpen(_ lines: [String]) -> Bool {
        let recent = lines.suffix(20).map { $0.trimmingCharacters(in: .whitespaces) }
        return recent.contains("Rewind") && recent.contains { $0.lowercased().hasPrefix("esc to cancel") }
    }

    private static let menuFooters = ["esc to close", "esc to cancel", "esc to go back", "esc back", "esc exit",
                                      // Antigravity CLI 1.6.1's panels ("Keyboard: ↑/↓ Navigate  enter Save  esc Close";
                                      // /hooks has no Esc hint at all).
                                      "esc close", "esc cancel", "esc go back", "↑/↓ navigate · enter select"]

    /// A slash-command menu (/model, /resume, /mcp, /config, /permissions ...) is open: one of its
    /// footers is in the last few non-empty lines. A cheap text check, run on every redraw.
    /// Claude's last step after several questions: a review with Submit selected. Older versions
    /// ask "Ready to submit your answers?"; newer ones show "Review your answers".
    static func isSubmitReview(_ lines: [String]) -> Bool {
        // Since 2.1.348 the review is just the answers, then "❯ 1. Submit answers" / "2. Cancel".
        if lines.contains(where: { clean($0).hasPrefix("❯ 1. Submit answers") }),
           lines.contains(where: { clean($0) == "2. Cancel" }) {
            return true
        }
        return lines.contains { $0.contains("Ready to submit your answers?") }
            || (lines.contains { $0.contains("Review your answers") }
                && lines.contains { clean($0).hasPrefix("❯ 1. Submit") })
    }

    /// The question with its web addresses tappable (Claude often puts a mock-up's link there).
    static func linkedQuestion(_ text: String) -> AttributedString {
        var out = AttributedString(text)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return out }
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: out),
                  let upper = AttributedString.Index(range.upperBound, within: out) else { continue }
            out[lower..<upper].link = url
            out[lower..<upper].underlineStyle = .single
        }
        return out
    }

    static func menuOpen(_ lines: [String]) -> Bool { menuFooterIndex(lines) != nil }

    private static func menuFooterIndex(_ lines: [String]) -> Int? {
        var seen = 0
        var i = lines.count - 1
        // Only the bottom two lines: a menu's footer is its last line (Claude may print a hint
        // line under it); anything higher is the agent's own output.
        while i >= 0, seen < 2 {
            let line = lines[i]
            if !line.allSatisfy(\.isWhitespace) {
                seen += 1
                if menuFooters.contains(where: { line.localizedCaseInsensitiveContains($0) }) { return i }
            }
            i -= 1
        }
        return nil
    }

    /// The open menu's title: the first line of the block (up to the previous blank line) above its footer.
    static func menuTitle(_ lines: [String]) -> String? {
        guard let footer = menuFooterIndex(lines) else { return nil }
        // Claude draws its panels (/permissions, /config …) under a horizontal rule: the title is
        // the first line below it. Its footer can wrap, so the line above the footer isn't safe.
        if let rule = (max(0, footer - 40)..<footer).last(where: { isFullRule(lines[$0]) }),
           let first = lines[(rule + 1)..<footer].map(clean).first(where: { !$0.isEmpty }) {
            return first
        }
        var title: String?
        var i = footer - 1
        var n = 0
        while i >= 0, n < 12 {
            let line = clean(lines[i])
            if line.isEmpty { if title != nil { break } } else { title = line; n += 1 }
            i -= 1
        }
        return title
    }

    /// Whether the screen asks something Yes/No/numbered buttons can answer.
    static func isAsking(_ lines: [String]) -> Bool {
        if inLogin(lines) { return false }
        if !choices(in: lines).isEmpty { return true }
        if needsLogin(in: lines) { return false }
        return lines.contains { $0.contains("?") }
    }

    /// Claude's native approval menu can appear before herdr reports it as blocked.
    static func showsApprovalChoices(in lines: [String]) -> Bool {
        guard menuOpen(lines), !inLogin(lines) else { return false }
        let options = choices(in: Array(lines.suffix(20)))
        // AskUserQuestion: Yes/No answers there are a question, which its own card answers. Its
        // free-text option was "Type something." with "Chat about this"; since 2.1.339 it is
        // "Type something else" alone. Key hints are lower case since 2.1.341.
        if options.contains(where: {
            let label = $0.label.lowercased()
            return label.hasPrefix("type something") || label == "chat about this"
        }) {
            return false
        }
        return options.contains(where: \.selected)
            && options.contains { $0.label.lowercased().hasPrefix("yes") }
            && options.contains { $0.label.lowercased().hasPrefix("no") }
    }

    private static let borders: Set<Character> = Set("│┃║╭╮╰╯┌┐└┘─━═┆┊╎|")
    private static let markers: Set<Character> = Set("❯›>▶►→➤▸")

    /// A line without box-drawing borders or surrounding spaces.
    private static func isFullRule(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.count >= 10 && t.allSatisfy { "─━═▔▁-".contains($0) }
    }

    /// Claude Code's and Antigravity's folder check at start ("Accessing workspace:", the folder,
    /// then "❯ No, exit" / "Yes, I trust this folder", unnumbered; Antigravity marks with `>`): arrow presses from the selected row
    /// to Yes, when the folder it names is exactly `folder`.
    static func trustSteps(in lines: [String], folder: String) -> Int? {
        let text = lines.map(clean)
        guard let at = text.firstIndex(where: { $0.lowercased().hasPrefix("accessing workspace") }),
              let shown = text[(at + 1)...].first(where: { !$0.isEmpty }) else { return nil }
        // Only the exact folder (Claude Code writes it in full): a "~/…" form isn't matched, as
        // the machine's home isn't known here.
        guard shown == folder,
              let yes = text.lastIndex(where: { String($0.drop(while: { "❯>".contains($0) }))
                  .trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("yes, i trust this folder") }),
              let selected = text[(at + 1)...].firstIndex(where: { $0.hasPrefix("❯") || $0.hasPrefix(">") }) else { return nil }
        return yes - selected
    }

    static func clean(_ line: String) -> String {
        var chars = Substring(line)
        while let f = chars.first, f.isWhitespace || borders.contains(f) { chars = chars.dropFirst() }
        while let l = chars.last, l.isWhitespace || borders.contains(l) { chars = chars.dropLast() }
        return String(chars)
    }

    private static func choice(_ line: String) -> AnswerChoice? {
        var text = Substring(clean(line))
        var selected = false
        if let f = text.first, markers.contains(f) {
            selected = true
            text = text.dropFirst().drop { $0.isWhitespace }
        }
        let digits = text.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 2, let n = Int(digits) else { return nil }
        let rest = text.dropFirst(digits.count)
        guard rest.first == ".", rest.dropFirst().first?.isWhitespace == true else { return nil }
        let label = clean(String(rest.dropFirst()))
        guard !label.isEmpty else { return nil }
        return AnswerChoice(number: n, label: label, selected: selected)
    }

    private static func run(in lines: [String]) -> (start: Int, choices: [AnswerChoice])? {
        guard let bottom = lines.lastIndex(where: { choice($0) != nil }) else { return cursorMenu(in: lines) }
        var found: [AnswerChoice] = []
        var start = bottom
        var i = bottom
        // Lines between two choices continue the one above them: a long option wraps on a
        // narrow terminal ("2. Yes, and always allow … for" / "commands that start with 'ls'").
        // Lines indented to the label's column or deeper are the option's description instead
        // ("❯ 1. Relay to GitHub (Recommended)" / "     The relay files each report…").
        var wrapped: [(text: String, indent: Int)] = []
        // The last option's own continuation lines sit below it, up to a blank line or a rule.
        // Only its description (aligned with the label or deeper), never the prompt's key hints.
        let lastColumn = labelColumn(lines[bottom])
        var k = bottom + 1
        while k < lines.count, wrapped.count < 12 {
            let text = clean(lines[k])
            let indent = lines[k].prefix { $0 == " " || borders.contains($0) }.count
            guard !text.isEmpty, !isRule(lines[k]), indent >= lastColumn, choice(lines[k]) == nil,
                  !isKeyHint(text) else { break }
            wrapped.insert((text, indent), at: 0)
            k += 1
        }
        while i >= 0 {
            if let c = choice(lines[i]) {
                guard found.isEmpty || c.number == found[0].number - 1 else { break }
                let column = labelColumn(lines[i])
                let below = wrapped.reversed()
                let label = ([c.label] + below.filter { $0.indent < column }.map(\.text)).joined(separator: " ")
                let detail = below.filter { $0.indent >= column }.map(\.text).joined(separator: " ")
                found.insert(AnswerChoice(number: c.number, label: label, selected: c.selected, detail: detail), at: 0)
                wrapped = []
                start = i
                if c.number == 1 { break }
            } else {
                let text = clean(lines[i])
                // A rule inside the menu (Claude's questions put one above "4. Chat about this")
                // separates options; it doesn't end the list.
                if !found.isEmpty, text.isEmpty, wrapped.isEmpty,
                   lines[i].contains(where: { $0 == "─" || $0 == "━" }) {
                    i -= 1
                    continue
                }
                guard !found.isEmpty, !text.isEmpty, wrapped.count < 12 else { break }
                wrapped.append((text, lines[i].prefix { $0 == " " || borders.contains($0) }.count))
            }
            i -= 1
        }
        guard found.first?.number == 1 else { return nil }
        return (start, found)
    }

    /// Where a numbered option's label starts on its line ("❯ 1. Yes" → 5).
    private static func labelColumn(_ line: String) -> Int {
        guard let dot = line.firstIndex(of: ".") else { return 0 }
        let after = line[line.index(after: dot)...].prefix { $0 == " " }.count
        return line.distance(from: line.startIndex, to: dot) + 1 + after
    }

    /// The question's lines above the choices: a long question wraps on a narrow terminal
    /// ("Second Wind's app icon (page just opened): which" / "one ships?"), so it runs up to a
    /// blank line or a rule, including all wrapped lines. `first` is its top line's index.
    private static func questionLines(in lines: [String]) -> (first: Int, text: [String])? {
        guard let start = run(in: lines)?.start else { return nil }
        var j = start - 1
        while j >= 0, clean(lines[j]).isEmpty, !isRule(lines[j]) { j -= 1 }
        var out: [String] = []
        while j >= 0 {
            let text = clean(lines[j])
            if text.isEmpty || isRule(lines[j]) { break }
            out.insert(text, at: 0)
            j -= 1
        }
        return out.isEmpty ? nil : (j + 1, out)
    }

    /// A prompt's footer of key hints ("Enter to select · ↑/↓ to navigate · Esc to cancel"):
    /// hints joined by "·", or a line that starts with one. Not a description that mentions a key.
    private static func isKeyHint(_ text: String) -> Bool {
        let t = text.lowercased()
        let hint = ["esc to", "enter to", "↑/↓", "tab to", "ctrl+"]
        if t.contains("·") { return hint.contains { t.contains($0) } }
        return hint.contains { t.hasPrefix($0) }
    }

    private static func isRule(_ line: String) -> Bool { line.contains("──") || line.contains("━━") }

    /// A menu without numbers, picked with the arrow keys ("❯ Deny, and tell Claude what to do
    /// differently (esc)" / "  Allow for this session"): the line with the cursor and the options
    /// aligned with its label, above and below, up to a blank line. Numbered in order, so the card
    /// answers it like any other (arrows to the option, then Return). A lone "❯" line (an agent's
    /// own input prompt) isn't a menu: it takes at least two options.
    private static func cursorMenu(in lines: [String]) -> (start: Int, choices: [AnswerChoice])? {
        guard let at = lines.lastIndex(where: { line in
            let text = clean(line)
            guard let f = text.first, markers.contains(f) else { return false }
            return !text.dropFirst().trimmingCharacters(in: .whitespaces).isEmpty
        }) else { return nil }
        // The label's column on the cursor line: the options below and above start there.
        let raw = lines[at]
        guard let marker = raw.firstIndex(where: { markers.contains($0) }),
              let labelStart = raw[raw.index(after: marker)...].firstIndex(where: { !$0.isWhitespace })
        else { return nil }
        let column = raw.distance(from: raw.startIndex, to: labelStart)
        func option(_ line: String) -> String? {
            let lead = line.prefix { $0 == " " }.count
            guard lead == column else { return nil }
            let text = clean(line)
            guard let f = text.first, !markers.contains(f), !borders.contains(f) else { return nil }
            return text
        }
        var above: [String] = []
        var i = at - 1
        while i >= 0, let text = option(lines[i]) { above.insert(text, at: 0); i -= 1 }
        var below: [String] = []
        var j = at + 1
        while j < lines.count, let text = option(lines[j]) { below.append(text); j += 1 }
        let selected = clean(String(raw[labelStart...]))
        // Claude echoes slash commands with the same cursor glyph as a menu.
        guard !selected.hasPrefix("/") else { return nil }
        let labels = above + [selected] + below
        guard labels.count >= 2, labels.count <= 9 else { return nil }
        let choices = labels.enumerated().map { n, label in
            AnswerChoice(number: n + 1, label: label, selected: n == above.count)
        }
        return (at - above.count, choices)
    }

    /// What is being asked about: the lines just above the question, back to a rule or a blank
    /// line ("Requesting permission for:" / "ls -la /home/x"), top first.
    static func context(in lines: [String]) -> [String] {
        guard let start = run(in: lines)?.start else { return [] }
        var j = (questionLines(in: lines)?.first ?? start) - 1 // above the question
        while j >= 0, clean(lines[j]).isEmpty { j -= 1 }       // and the gap above it
        var out: [String] = []
        while j >= 0 {
            let text = clean(lines[j])
            if text.isEmpty || lines[j].contains("──") || lines[j].contains("━━") { break }
            out.insert(text, at: 0)
            j -= 1
        }
        return out
    }

    /// The bottom-most run of consecutive numbered choices (1., 2., …, starting at 1) on screen,
    /// with box-drawing borders and selection markers stripped; empty when there is none.
    static func choices(in lines: [String]) -> [AnswerChoice] { run(in: lines)?.choices ?? [] }

    /// The question above the choices, its wrapped lines joined, if any.
    static func question(in lines: [String]) -> String? {
        questionLines(in: lines)?.text.joined(separator: " ")
    }

    /// Whether the question a choice came from is still on screen: same number and same label.
    static func isStillShown(_ choice: AnswerChoice, in lines: [String]) -> Bool {
        choices(in: lines).contains { $0.number == choice.number && $0.label == choice.label }
    }

    /// Arrow presses from the selected row to the target: positive is down.
    static func steps(to choice: AnswerChoice, in current: [AnswerChoice]) -> Int {
        let from = current.firstIndex { $0.selected } ?? 0
        let to = current.firstIndex { $0.number == choice.number } ?? from
        return to - from
    }
}

extension ScreenFrame {
    /// The screen as plain text, one string per row.
    var textLines: [String] {
        lines.map { row in row.map { $0.text.isEmpty ? ($0.width == 0 ? "" : " ") : $0.text }.joined() }
    }
}

/// Cursor movement changes how many arrows to send, never what the user approved.
struct ApprovalFingerprint: Equatable {
    let terminal: String
    let question: String
    let context: [String]
    let choices: [AnswerChoice]

    init(terminal: String, lines: [String], fallback: String = "") {
        self.terminal = terminal
        question = (AnswerParser.question(in: lines) ?? fallback).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        context = AnswerParser.context(in: lines)
        choices = AnswerParser.choices(in: lines).map {
            AnswerChoice(number: $0.number, label: $0.label, selected: false, detail: $0.detail)
        }
    }
}

struct ApprovalConfirmation: Equatable {
    let prompt: ApprovalFingerprint
    let number: Int
    var deadline = ContinuousClock.now.advanced(by: .seconds(8))

    func matches(_ current: ApprovalFingerprint, number: Int, now: ContinuousClock.Instant = .now) -> Bool {
        prompt == current && self.number == number && now < deadline
    }
}

struct ApprovalLayout {
    let heading: String
    let warning: String?
    let actions: [AnswerChoice]
    let command: String
    let table: String?

    static func affirmative(_ choice: AnswerChoice) -> Bool {
        let label = choice.label.lowercased()
        return ["yes", "allow", "approve"].contains { label.hasPrefix($0) }
    }

    init(question: String, context: [String], choices: [AnswerChoice], danger: String?) {
        let text = context.joined(separator: "\n")
        command = text
        // Only name a single, unambiguous target. Keep the agent's wording for complex SQL.
        let match = text.firstMatch(of: /(?i)\bdrop\s+table\s+([a-z_][a-z0-9_.]*)["']?;?\s*$/)
        if danger != nil, let match, !text[..<match.range.lowerBound].contains(where: { ";&|\n".contains($0) }) {
            // Put the safe action first, retaining the original numbers for terminal input.
            actions = choices.map({ $0.label.lowercased() }) == ["yes", "no"] ? Array(choices.reversed()) : choices
            table = String(match.1)
            heading = "Drop \(match.1)?"
            warning = "Dangerous: This deletes the table and its contents."
        } else {
            actions = choices
            table = nil
            heading = question
            warning = danger.map { "Dangerous: \($0)" }
        }
    }

    func label(_ choice: AnswerChoice, confirming: Bool) -> String {
        let label = choice.label.lowercased()
        if table != nil && label == "no" { return "Keep table" }
        if table != nil && label == "yes" { return confirming ? "Confirm drop table" : "Drop table…" }
        if warning != nil && label == "yes" { return confirming ? "Confirm run command" : "Run command…" }
        return confirming ? "Tap again to confirm: \(choice.label)" : choice.label
    }
}

/// Replaces NeedsYouBar inside the chat. Falls back to NeedsYouBar's Yes/No/Return/Esc buttons
/// when no numbered choices are on screen.
struct AnswerCard: View {
    let status: TerminalStatus?
    let model: TerminalScreenModel
    let palette: ChatPalette
    /// Called with the question and the answer picked, so the chat can keep a record of it.
    var onAnswer: ((String, String) -> Void)?
    /// Where this prompt is (machine, folder, agent): with it, a Yes to a plain command offers
    /// "Always allow" afterwards.
    var scope: ApprovalScope?
    @Environment(\.colorScheme) private var scheme
    @State private var tapped = 0
    @State private var approvals = 0
    @State private var refusals = 0
    @State private var changed = false
    @State private var loginError: String?
    let approving: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var generation = 0
    @State private var confirming: ApprovalConfirmation?
    /// The on-device explanation of the command it belongs to; kept per command, so a stale one
    /// never shows for a different command.
    @State private var explained: (command: String, text: String)?
    private let explainer = CommandExplainer(writer: OnDeviceText.shared)

    /// On a demo machine: the explanation is the demo's fixed sentence, not the model's.
    var demo = false
    let rowID: String?

    init(status: TerminalStatus?, model: TerminalScreenModel, palette: ChatPalette,
         scope: ApprovalScope? = nil, demo: Bool = false, rowID: String? = nil, approving: Bool = false, onAnswer: ((String, String) -> Void)? = nil) {
        self.approving = approving
        self.rowID = rowID
        self.demo = demo
        self.status = status
        self.model = model
        self.palette = palette
        self.scope = scope
        self.onAnswer = onAnswer
    }

    var body: some View {
        let lines = model.frame.textLines
        let choices = AnswerParser.choices(in: lines)
        // Only a question near the prompt counts: a "?" higher up is the conversation.
        let asked = lines.suffix(12).last(where: { $0.contains("?") }).map(AnswerParser.clean)
        // Claude Code and Codex ask with numbered menus that ignore y/n: if none was read, the
        // generic Yes/No buttons would answer nothing.
        let app = status?.app?.lowercased() ?? ""
        let numberedOnly = ["claude", "claude-code", "codex"].contains(app)
        if choices.isEmpty, AnswerParser.rewindOpen(lines) {
            rewindCard
        } else if let step = AnswerParser.loginStep(in: lines) {
            LoginStepCard(step: step, model: model, palette: palette)
        } else if let first = AnswerParser.loginChoices(in: lines).first, choices.contains(first) {
            card(choices, question: "Choose a Claude sign-in method", context: [])
        } else if !AnswerParser.showsApprovalChoices(in: lines), AnswerParser.showSignedOut(in: lines, status: status) {
            loginCard
        } else if choices.isEmpty, let asked, !numberedOnly, let reason = DangerousCommand.check(asked) {
            // The generic Yes/No buttons are no place to approve this one.
            notice(title: "Dangerous: \(reason)",
                   detail: "\(asked)\nOpen the terminal (top right) to answer this one.", danger: true,
                   explanation: explanation(for: asked))
                .task(id: asked) { await explain(asked) }
        } else if choices.isEmpty, let asked, !numberedOnly {
            NeedsYouBar(status: status, model: model, dark: scheme == .dark) { answer in
                onAnswer?(asked, answer)
            }
        } else if choices.isEmpty {
            // Blocked, but nothing on screen to answer: Yes/No would only type letters into the
            // agent's input. Say so instead, and point at the terminal.
            notice(title: status?.title ?? asked ?? "Waiting for you",
                   detail: [status?.msg, "Bergr couldn't read the choices. Open the terminal (top right) to answer."]
                       .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
        } else {
            card(choices, question: AnswerParser.question(in: lines), context: AnswerParser.context(in: lines))
        }
    }

    /// Claude's login on the machine expired: one button runs /login (clearing anything typed first).
    private var loginCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Claude is signed out on this machine", systemImage: "person.crop.circle.badge.exclamationmark")
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.text)
            Text(model.textLines.contains { $0.contains("security unlock-keychain") }
                 ? "Claude reports a locked keychain. Unlock the login keychain on the Mac running Claude, then retry."
                 : "Pick the account type, open the sign-in link, and paste the code back here.")
                .font(.footnote)
                .foregroundStyle(palette.secondary)
            Button {
                if model.watching { model.setWatching(false) }
                tapped += 1
                Task { @MainActor in
                    loginError = nil
                    guard model.hasForegroundAgent(.claude) else {
                        loginError = "Claude isn’t in front. Open the terminal to sign in."
                        return
                    }
                    if model.menuOpen, !(await model.closeMenu()) {
                        loginError = "Couldn’t close the menu. Open the terminal to continue."
                        return
                    }
                    await model.automate {
                        guard model.hasForegroundAgent(.claude), AnswerParser.needsLogin(in: model.textLines),
                              !AnswerParser.inLogin(model.textLines), !AnswerParser.menuOpen(model.textLines) else {
                            loginError = "The terminal changed. Open it to continue signing in."
                            return
                        }
                        model.press(.letter("u"), modifiers: .control)
                        model.type("/login")
                        try? await Task.sleep(for: .milliseconds(150))
                        model.press(.enter)
                    }
                }
            } label: {
                Text("Run /login")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.onAccent)
                    .frame(maxWidth: .infinity, minHeight: PlatformMetrics.controlHeight)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(PressStyle())
            if let loginError {
                Text(loginError).font(.footnote).foregroundStyle(palette.secondary)
            }
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .sensoryFeedback(.impact(weight: .light), trigger: tapped)
    }

    /// Claude's Rewind menu is open (Esc pressed twice); one tap closes it.
    private var rewindCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Rewind is open", systemImage: "clock.arrow.circlepath")
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.text)
            Text("Claude's rewind menu opened (Esc pressed twice). Close it to type again, or open the terminal to pick a message to rewind to.")
                .font(.footnote)
                .foregroundStyle(palette.secondary)
            Button {
                model.press(.escape)
                tapped += 1
            } label: {
                Text("Close Rewind")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.onAccent)
                    .frame(maxWidth: .infinity, minHeight: PlatformMetrics.controlHeight)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(PressStyle())
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .sensoryFeedback(.impact(weight: .light), trigger: tapped)
    }

    /// What the on-device model says the command would do, for the command shown now (nil until
    /// it answers, and when it can't).
    private func explanation(for command: String) -> String? {
        guard let explained, explained.command == command else { return nil }
        return explained.text
    }

    private func explain(_ command: String) async {
        let text = demo ? DemoChat.explanation(for: command) : await explainer.explain(command)
        explained = text.map { (command: command, text: $0) }
    }

    private func notice(title: String, detail: String, danger: Bool = false, explanation: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: danger ? "exclamationmark.triangle.fill" : "hand.raised.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(danger ? Color.red : palette.text)
            if let explanation {
                Text(explanation).font(.footnote).foregroundStyle(palette.text)
            }
            Text(detail).font(.footnote).foregroundStyle(palette.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func card(_ choices: [AnswerChoice], question: String?, context: [String]) -> some View {
        let commandText = ([question ?? ""] + context).joined(separator: "\n")
        let danger = DangerousCommand.check(commandText)
        let prompt = fingerprint(model.frame.textLines)
        let layout = ApprovalLayout(question: question ?? status?.title ?? "Waiting for you",
                                    context: context, choices: choices, danger: danger)
        let buttons = VStack(spacing: 8) {
            ForEach(approving ? layout.actions : choices, id: \.number) { choice in
                let primary = choice.number == 1 && ApprovalLayout.affirmative(choice)
                let risky = danger != nil && ApprovalLayout.affirmative(choice)
                let confirm = risky && confirming?.matches(prompt, number: choice.number) == true
                Button {
                    guard scenePhase == .active, fingerprint(model.frame.textLines) == prompt else {
                        questionChanged()
                        return
                    }
                    if risky && confirming?.matches(prompt, number: choice.number) != true {
                        confirming = ApprovalConfirmation(prompt: prompt, number: choice.number)
                        tapped += 1
                    } else {
                        let authorization = risky ? confirming : nil
                        confirming = nil
                        select(choice, prompt: prompt, authorization: authorization)
                    }
                } label: {
                    HStack(spacing: 10) {
                        if !approving || layout.table == nil {
                        Text("\(choice.number)").font(.footnote.monospacedDigit())
                    }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(approving ? layout.label(choice, confirming: confirm)
                                 : confirm ? "Tap again to confirm: \(choice.label)" : choice.label)
                                .font(.callout)
                            if !choice.detail.isEmpty { Text(choice.detail).font(.footnote) }
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundStyle(risky ? Color.white : primary ? palette.onAccent : palette.text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: PlatformMetrics.controlHeight)
                    .background(risky ? destructiveFill(confirm) : primary ? palette.accent : palette.bubble,
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(PressStyle())
                .accessibilityIdentifier(rowID.map { "answer-\($0)-\(choice.number)" } ?? "")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        return VStack(alignment: .leading, spacing: 8) {
            if approving {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(layout.heading)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(palette.text)
                        if let warning = layout.warning {
                            Label(warning, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(palette.text)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        confirming = nil
                        if model.watching { model.setWatching(false) }
                        onAnswer?(AnswerParser.question(in: model.frame.textLines) ?? status?.title ?? "Question", "Canceled (esc)")
                        model.press(.escape)
                        tapped += 1
                    } label: {
                        Text("esc").font(.callout.monospaced()).frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(PressStyle())
                    .foregroundStyle(palette.secondary)
                    .accessibilityLabel("Escape")
                }
                .layoutPriority(2)
                if !layout.command.isEmpty || explanation(for: commandText) != nil {
                    let details = VStack(alignment: .leading, spacing: 6) {
                        if let explanation = explanation(for: commandText) {
                            Text(explanation).font(.footnote)
                        }
                        if !layout.command.isEmpty {
                            Text(layout.command).font(.footnote.monospaced()).textSelection(.enabled)
                        }
                    }
                    .foregroundStyle(palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.codeBackground, in: RoundedRectangle(cornerRadius: 12))
                    ViewThatFits(in: .vertical) {
                        details
                        ScrollView { details }.id(layout.command)
                    }
                    .frame(minHeight: 44, maxHeight: 156)
                }
                if changed {
                    Text("The question changed").font(.footnote).foregroundStyle(palette.secondary)
                }
                // Only exceptionally tall menus need to scroll. Start at plain Yes.
                ViewThatFits(in: .vertical) {
                    buttons
                    ScrollView { buttons }
                }
                .layoutPriority(1)
            } else {
                if let danger {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Dangerous: \(danger)", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.red)
                        if let explanation = explanation(for: commandText) {
                            Text(explanation)
                                .font(.footnote)
                                .foregroundStyle(palette.text)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                // What is being approved, so "Yes" is never a blind answer.
                if !context.isEmpty {
                    Text(context.joined(separator: "\n"))
                        .font(.footnote.monospaced())
                        .foregroundStyle(palette.text)
                        .lineLimit(6)
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.codeBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                Text(question ?? status?.title ?? "Waiting for you")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.text)
                    .lineLimit(5)
                    .padding(.horizontal, 4)
                buttons
                HStack {
                    if changed {
                        Text("The question changed").font(.footnote).foregroundStyle(palette.secondary)
                    }
                    Spacer()
                    Button {
                        if model.watching { model.setWatching(false) }
                        onAnswer?(AnswerParser.question(in: model.frame.textLines) ?? status?.title ?? "Question", "Canceled (esc)")
                        model.press(.escape)
                        tapped += 1
                    } label: {
                        Text("esc").font(.callout.monospaced()).padding(.horizontal, 12).frame(minHeight: PlatformMetrics.controlHeight)
                    }
                    .buttonStyle(PressStyle())
                    .foregroundStyle(palette.secondary)
                    .accessibilityLabel("Escape")
                }
            }
        }
        .onChange(of: prompt) { invalidateConfirmation() }
        .onChange(of: scenePhase) { invalidateConfirmation() }
        .onDisappear { invalidateConfirmation() }
        .task(id: confirming) {
            guard let pending = confirming else { return }
            try? await ContinuousClock().sleep(until: pending.deadline)
            if !Task.isCancelled, confirming == pending { confirming = nil }
        }
        .padding(12)
        .dynamicTypeSize(...(approving ? DynamicTypeSize.accessibility2 : .xxLarge))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .sensoryFeedback(.impact(weight: .light), trigger: tapped)
        .sensoryFeedback(.impact(weight: .heavy, intensity: 0.8), trigger: approvals)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.5), trigger: refusals)
        .task(id: danger == nil ? nil : commandText) {
            guard danger != nil else { return }
            await explain(commandText)
        }
    }

    private func destructiveFill(_ confirm: Bool) -> Color {
        approving ? Color(red: 0.72, green: 0.09, blue: 0.15) : Color.red.opacity(confirm ? 1 : 0.7)
    }

    private func fingerprint(_ lines: [String]) -> ApprovalFingerprint {
        ApprovalFingerprint(terminal: rowID ?? String(describing: ObjectIdentifier(model)),
                            lines: lines, fallback: status?.title ?? "")
    }

    private func invalidateConfirmation() {
        confirming = nil
        generation += 1
    }

    private func questionChanged() {
        invalidateConfirmation()
        tapped += 1
        changed = true
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            changed = false
        }
    }

    private func select(_ choice: AnswerChoice, prompt: ApprovalFingerprint, authorization: ApprovalConfirmation?) {
        let initial = generation
        Task { @MainActor in
            await model.automate {
                // Another automation may have held the queue since the tap.
                let lines = model.frame.textLines
                guard initial == generation, scenePhase == .active, fingerprint(lines) == prompt,
                      AnswerParser.isStillShown(choice, in: lines),
                      authorization?.matches(prompt, number: choice.number) != false else {
                    questionChanged()
                    return
                }
                if ApprovalLayout.affirmative(choice) { approvals += 1 } else { refusals += 1 }
                if model.watching { model.setWatching(false) }
                let steps = AnswerParser.steps(to: choice, in: AnswerParser.choices(in: lines))
                for _ in 0..<abs(steps) { model.press(steps > 0 ? .down : .up) }
                model.press(.enter)
                if choice.number == 1, choice.label == "Yes", let scope,
                   let command = ApprovalRuleMatcher.promptCommand(lines: lines, cols: model.frame.cols, agent: status?.app) {
                    AlwaysAllowOffers.shared.offer(command: command, scope: scope)
                }
                let question = ([AnswerParser.question(in: lines)].compactMap { $0 } + prompt.context.suffix(1)).joined(separator: " — ")
                onAnswer?(question.isEmpty ? (status?.title ?? "Question") : question, choice.label)
            }
        }
    }

}

/// Claude Code's /login, finished from the chat: open the sign-in page, paste the code it gives.
struct LoginStepCard: View {
    let step: AnswerParser.LoginStep
    let model: TerminalScreenModel
    let palette: ChatPalette
    @State private var code = ""
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch step {
            case .pasteCode(let url):
                Label("Sign in to Claude", systemImage: "person.crop.circle.badge.checkmark")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.text)
                Text("Open the sign-in page, approve, then paste the code it shows here.")
                    .font(.footnote)
                    .foregroundStyle(palette.secondary)
                if let url {
                    Button { openURL(url) } label: {
                        Label("Open Sign-In Page", systemImage: "safari")
                            .frame(maxWidth: .infinity, minHeight: PlatformMetrics.controlHeight)
                    }
                    .buttonStyle(.bordered)
                }
                HStack(spacing: 8) {
                    TextField("Paste code", text: $code)
                        .noAutocapitalization()
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                        .padding(.horizontal, 12)
                        .frame(minHeight: PlatformMetrics.controlHeight)
                        .background(palette.bubble, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Button {
                        if let pasted = Pasteboard.string { code = pasted }
                    } label: {
                        Image(systemName: "doc.on.clipboard").frame(width: PlatformMetrics.controlHeight, height: PlatformMetrics.controlHeight)
                    }
                    .macPlainButton()
                    .accessibilityLabel("Paste")
                }
                Button {
                    if model.watching { model.setWatching(false) }
                    let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
                    code = ""
                    Task { @MainActor in
                        // Let the paste land before Enter, or the prompt can take Enter first.
                        await model.automate {
                            model.paste(text)
                            try? await Task.sleep(for: .milliseconds(300))
                            model.press(.enter)
                        }
                    }
                } label: {
                    Text("Sign In")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(palette.onAccent)
                        .frame(maxWidth: .infinity, minHeight: PlatformMetrics.controlHeight)
                        .background(palette.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(PressStyle())
                .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            case .succeeded:
                Label("Signed in", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.green)
                Button {
                    model.press(.enter)
                } label: {
                    Text("Continue")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(palette.onAccent)
                        .frame(maxWidth: .infinity, minHeight: PlatformMetrics.controlHeight)
                        .background(palette.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(PressStyle())
            }
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
}

/// The "Always allow" offer after a Yes to a plain command, kept for a few seconds after the card
/// goes away (the prompt is answered, so the card itself hides).
@MainActor @Observable
final class AlwaysAllowOffers {
    static let shared = AlwaysAllowOffers()
    struct Offer: Equatable {
        let command: String
        let scope: ApprovalScope
        let id = UUID()
    }
    private(set) var current: Offer?

    func offer(command: String, scope: ApprovalScope) {
        let covered = ApprovalRuleStore.shared.rules.contains {
            ApprovalRuleMatcher.matches($0, machine: scope.machine, cwd: scope.cwd, agent: scope.agent, command: command)
        }
        guard !covered else { return }
        let offer = Offer(command: command, scope: scope)
        current = offer
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            if self.current == offer { self.current = nil }
        }
    }

    func dismiss() { current = nil }
}

/// "Always allow `npm test` here": one tap makes the rule; the menu picks a shorter prefix instead.
struct AlwaysAllowBanner: View {
    let offer: AlwaysAllowOffers.Offer
    let palette: ChatPalette

    var body: some View {
        HStack(spacing: 8) {
            Button {
                ApprovalRuleStore.shared.add(scope: offer.scope, command: offer.command, prefix: false)
                AlwaysAllowOffers.shared.dismiss()
            } label: {
                Text("Always allow `\(offer.command)` here")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(PressStyle())
            .foregroundStyle(palette.text)
            Menu {
                ForEach(ApprovalRuleMatcher.prefixes(of: offer.command), id: \.self) { prefix in
                    Button {
                        ApprovalRuleStore.shared.add(scope: offer.scope, command: prefix, prefix: true)
                        AlwaysAllowOffers.shared.dismiss()
                    } label: {
                        Text("Commands starting with \(prefix)")
                        if let warning = ApprovalRuleMatcher.prefixWarning(prefix) { Text(LocalizedStringKey(warning)) }
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle").frame(minWidth: 32, minHeight: 32)
            }
            .accessibilityLabel("Allow a prefix")
            Button { AlwaysAllowOffers.shared.dismiss() } label: {
                Image(systemName: "xmark").frame(minWidth: 32, minHeight: 32)
            }
            .macPlainButton()
            .foregroundStyle(palette.secondary)
            .accessibilityLabel("Not now")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
}
