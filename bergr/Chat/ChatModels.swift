import HerdrKit
import SwiftUI

/// Effort levels as the agents' pickers name them.
enum EffortName {
    static func display(_ effort: String) -> String {
        switch effort.lowercased() {
        case "xhigh": "Extra high"
        default: effort.prefix(1).uppercased() + effort.dropFirst()
        }
    }
}

/// Codex updates its terminal footer as soon as a session model changes. Usage
/// in the transcript still describes the last request until another turn runs.
enum CodexModelStatus {
    static func read(_ lines: [String]) -> (model: String, effort: String?)? {
        for line in lines.suffix(6).reversed() {
            guard let end = line.range(of: " · ") else { continue }
            let folder = line[end.upperBound...].split(separator: "·", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard folder.hasPrefix("/") || folder == "~" || folder.hasPrefix("~/")
                || folder.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil else { continue }
            let words = line[..<end.lowerBound].split(whereSeparator: \.isWhitespace)
            guard let first = words.first, first.lowercased().hasPrefix("gpt-") else { continue }
            let level = words.last.map { $0.lowercased() }
            let effort = level.flatMap {
                ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"].contains($0) ? $0 : nil
            }
            let name = (effort == nil ? words[...] : words.dropLast()).joined(separator: " ")
            return (name, effort)
        }
        return nil
    }
}

/// Changes a running agent's model and effort the way a person would, through the terminal:
/// Claude Code takes `/model <id>` and `/effort <level>`; Codex has only a picker, so this opens
/// it, reads its numbered lists off the screen and moves to the right rows.
@MainActor
enum ModelSwitcher {
    /// nil when it went through; otherwise what went wrong.
    static func apply(agent: ChatAgent, model: TerminalScreenModel, option: ChatFeed.ModelOption,
                      effort: String?) async -> String? {
        var result: String?
        await model.automate { result = await applyKeys(agent: agent, model: model, option: option, effort: effort) }
        return result
    }

    private static func applyKeys(agent: ChatAgent, model: TerminalScreenModel, option: ChatFeed.ModelOption,
                                  effort: String?) async -> String? {
        if model.watching { model.setWatching(false) }
        switch agent {
        case .claude:
            await typeLine("/model \(option.id)", into: model)
            if let effort {
                try? await Task.sleep(for: .milliseconds(500))
                await typeLine("/effort \(effort)", into: model)
            }
            return nil
        case .codex:
            await typeLine("/model", into: model)
            guard let models = await waitForChoices(titled: "Select Model", in: model),
                  let row = models.first(where: { names($0.label, option.name) }) else {
                return await giveUp(model, "Codex's model list didn't show \(option.name). Try again.")
            }
            await pick(row, from: models, in: model)
            model.press(.enter)
            let level = effort ?? option.defaultEffort ?? "medium"
            guard let efforts = await waitForChoices(titled: "Reasoning Level", in: model),
                  let effortRow = efforts.first(where: { names($0.label, EffortName.display(level)) }) else {
                return await giveUp(model, "Codex's effort list didn't show \(EffortName.display(level)).")
            }
            await pick(effortRow, from: efforts, in: model)
            // `s`: for this session only; Enter would make it the default for every session.
            model.type("s")
            return nil
        case .antigravity:
            // A list (no numbers) under "Switch Model" (after a "Search:" field, CLI 1.6.1) with `>`
            // on the selected row and "(current)" after the active one, then effort on a
            // low · medium · high · xhigh slider moved with ←/→; Enter applies both.
            await typeLine("/model", into: model)
            var rows: [(name: String, selected: Bool)] = []
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(150))
                let lines = model.frame.textLines
                guard let top = lines.lastIndex(where: { $0.contains("Switch Model") }) else { continue }
                rows = AntigravityStatus.pickerRows(Array(lines[top...]))
                if !rows.isEmpty { break }
            }
            let (rowName, planner) = AntigravityStatus.split(option.name)
            guard let target = rows.firstIndex(where: { names($0.name, rowName) }) ?? rows.firstIndex(where: { names($0.name, option.name) }),
                  let from = rows.firstIndex(where: \.selected) else {
                return await giveUp(model, "Antigravity's model list didn't show \(option.name). Try again.")
            }
            for _ in 0..<abs(target - from) {
                model.press(target > from ? .down : .up)
                try? await Task.sleep(for: .milliseconds(40))
            }
            if let planner, rowName == "Orchestrator" {
                // Orchestrator: ←/→ cycle its planner (no effort; its budget is fixed).
                var found = false
                for _ in 0..<8 {
                    try? await Task.sleep(for: .milliseconds(200))
                    if let now = AntigravityStatus.planner(model.frame.textLines), now.contains(planner) { found = true; break }
                    model.press(.right)
                }
                guard found else { return await giveUp(model, "Antigravity's Orchestrator didn't offer \(planner) as planner.") }
            } else if let effort, option.efforts.contains(effort),
                      let wanted = AntigravityStatus.levels.firstIndex(of: effort) {
                // Where the slider starts isn't read reliably: all the way left, then to the level.
                for _ in AntigravityStatus.levels {
                    model.press(.left)
                    try? await Task.sleep(for: .milliseconds(40))
                }
                for _ in 0..<wanted {
                    model.press(.right)
                    try? await Task.sleep(for: .milliseconds(40))
                }
            }
            model.press(.enter)
            return nil
        }
    }

    /// A row's label starts with the name, followed by nothing or space ("GPT-6-Sol (current)  …").
    private static func names(_ label: String, _ name: String) -> Bool {
        let label = label.lowercased(), name = name.lowercased()
        return label == name || label.hasPrefix(name + " ")
    }

    private static func typeLine(_ text: String, into model: TerminalScreenModel) async {
        model.type(text)
        try? await Task.sleep(for: .milliseconds(150))
        model.press(.enter)
    }

    /// The numbered choices once a screen with that title shows, or nil after about 3 seconds.
    private static func waitForChoices(titled title: String, in model: TerminalScreenModel) async -> [AnswerChoice]? {
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(150))
            let lines = model.frame.textLines
            guard lines.contains(where: { $0.contains(title) }) else { continue }
            let choices = AnswerParser.choices(in: lines)
            if !choices.isEmpty { return choices }
        }
        return nil
    }

    private static func pick(_ row: AnswerChoice, from choices: [AnswerChoice], in model: TerminalScreenModel) async {
        let steps = AnswerParser.steps(to: row, in: choices)
        for _ in 0..<abs(steps) {
            model.press(steps > 0 ? .down : .up)
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    private static func giveUp(_ model: TerminalScreenModel, _ message: String) async -> String {
        model.press(.escape)
        try? await Task.sleep(for: .milliseconds(150))
        model.press(.escape)
        return message
    }
}

/// Permission modes, as each agent names them, and switching between them through the terminal:
/// Claude Code and Antigravity cycle with Shift+Tab (the status line names the current mode);
/// Codex has a `/permissions` picker (its status line names the current one too).
@MainActor
enum PermissionModes {
    static func modes(_ agent: ChatAgent) -> [String] {
        switch agent {
        case .claude: ["Auto", "Manual", "Accept edits", "Plan"]
        case .codex: ["Ask for approval", "Approve for me", "Full Access", "Read Only"]
        case .antigravity: ["Accept edits", "Auto", "Plan", "Default"]
        }
    }

    /// From the screen when its status line is there; else from what the agent's settings say
    /// (`saved`, e.g. Antigravity's "accept-edits"), since after reopening a chat the status
    /// line may not be on screen until the agent redraws.
    static func current(_ agent: ChatAgent, in lines: [String], saved: String? = nil) -> String? {
        if let onScreen = fromScreen(agent, lines) { return onScreen }
        switch saved?.lowercased() {
        case "accept-edits": return "Accept edits"
        case "auto": return "Auto"
        case "plan": return "Plan"
        case "default": return "Default"
        default: return nil
        }
    }

    private static func fromScreen(_ agent: ChatAgent, _ lines: [String]) -> String? {
        for line in lines.reversed() {
            let lower = line.lowercased()
            switch agent {
            case .claude:
                if lower.contains("auto mode on") { return "Auto" }
                if lower.contains("manual mode on") { return "Manual" }
                if lower.contains("accept edits on") { return "Accept edits" }
                if lower.contains("plan mode on") { return "Plan" }
            case .codex:
                guard line.contains(" · ") else { continue }
                if let mode = modes(.codex).first(where: { line.contains($0) }) { return mode }
            case .antigravity:
                // `accept-edits · Gemini 4 Argon · medium`; no mode word means the default mode.
                guard AntigravityStatus.read([line]) != nil else { continue }
                let first = line.split(separator: "·").first.map { $0.split(separator: " ").last.map(String.init) ?? "" } ?? ""
                switch first.lowercased() {
                case "accept-edits": return "Accept edits"
                case "auto": return "Auto"
                case "plan": return "Plan"
                default: return "Default"
                }
            }
        }
        return nil
    }

    /// nil when it went through; otherwise what went wrong.
    static func set(_ mode: String, agent: ChatAgent, model: TerminalScreenModel, saved: String? = nil) async -> String? {
        var result: String?
        await model.automate { result = await setKeys(mode, agent: agent, model: model, saved: saved) }
        return result
    }

    private static func setKeys(_ mode: String, agent: ChatAgent, model: TerminalScreenModel, saved: String?) async -> String? {
        if model.watching { model.setWatching(false) }
        let all = modes(agent)
        guard let target = all.firstIndex(of: mode) else { return nil }
        switch agent {
        case .claude, .antigravity:
            guard let now = current(agent, in: model.frame.textLines, saved: saved).flatMap({ all.firstIndex(of: $0) }) else {
                return "Couldn't tell which permission mode \(agent.displayName) is in. Check the terminal."
            }
            for _ in 0..<((target - now + all.count) % all.count) {
                model.press(.tab, modifiers: .shift)
                try? await Task.sleep(for: .milliseconds(250))
            }
            return nil
        case .codex:
            model.type("/permissions")
            try? await Task.sleep(for: .milliseconds(150))
            model.press(.enter)
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(150))
                let lines = model.frame.textLines
                guard lines.contains(where: { $0.contains("Permissions") }) else { continue }
                let choices = AnswerParser.choices(in: lines)
                guard let row = choices.first(where: { $0.label.hasPrefix(mode) }) else { continue }
                let steps = AnswerParser.steps(to: row, in: choices)
                for _ in 0..<abs(steps) {
                    model.press(steps > 0 ? .down : .up)
                    try? await Task.sleep(for: .milliseconds(40))
                }
                model.press(.enter)
                return nil
            }
            model.press(.escape)
            return "Codex didn't show its permissions list. Try again."
        }
    }
}

/// Antigravity records neither model nor effort in its files; its status line says both:
/// `accept-edits · Gemini Helium · medium` (no mode word in the default mode).
enum AntigravityStatus {
    static let levels = ["low", "medium", "high", "xhigh"]

    /// The status line ends with the model and an effort level; any model name, since the list
    /// changes between CLI versions (1.6.1 has "Orchestrator").
    static func read(_ lines: [String]) -> (model: String, effort: String?)? {
        for line in lines.reversed() {
            let parts = line.split(separator: "·").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2, levels.contains(parts[parts.count - 1].lowercased()) else { continue }
            // The status line sits at the right, after a run of spaces: an optional mode word,
            // the model, the effort ("auto · Gemini Helium · medium"). Other output ending in
            // "· high" ("Risk · high") isn't it. Orchestrator names its planner too
            // ("auto · Orchestrator · Gemini Carbon · high", CLI 1.6.1).
            let lead = parts[0].components(separatedBy: "  ")
            guard lead.count > 1, let first = lead.last?.trimmingCharacters(in: .whitespaces) else { continue }
            var segments = [first] + parts.dropFirst().dropLast()
            let modes = ["auto", "plan", "accept-edits", "default"]
            if modes.contains(segments[0].lowercased()) { segments.removeFirst() }
            else if segments.count > 1 && segments[0] != "Orchestrator" { continue }
            guard let model = segments.first, !model.isEmpty, model.count <= 40 else { continue }
            if model == "Orchestrator" {
                // Its reasoning budget is fixed: the effort shown is the planner's.
                guard segments.count == 2 else { continue }
                return ("Orchestrator (\(segments[1].replacingOccurrences(of: "Gemini ", with: "")))", nil)
            }
            guard segments.count == 1 else { continue }
            return (model, parts[parts.count - 1].lowercased())
        }
        return nil
    }

    /// "Orchestrator (Neon)" → ("Orchestrator", "Neon"): a picker row and its planner.
    static func split(_ name: String) -> (row: String, planner: String?) {
        guard name.hasSuffix(")"), let open = name.range(of: " (", options: .backwards) else { return (name, nil) }
        return (String(name[..<open.lowerBound]), String(name[open.upperBound...].dropLast()))
    }

    /// The planner Orchestrator's row has selected: "▸ Planner   ◂ [Gemini Carbon] ▸  2 of 3".
    static func planner(_ lines: [String]) -> String? {
        guard let line = lines.last(where: { $0.contains("Planner") }),
              let open = line.firstIndex(of: "["), let close = line[open...].firstIndex(of: "]") else { return nil }
        return String(line[line.index(after: open)..<close])
    }

    /// The model rows of the /model picker, from its "Switch Model" title down to the effort
    /// slider: name (without "(current)") and whether `>` marks it.
    static func pickerRows(_ lines: [String]) -> [(name: String, selected: Bool)] {
        var rows: [(name: String, selected: Bool)] = []
        for line in lines.dropFirst() {
            var text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("Effort") || text.hasPrefix("Keyboard:") { break }
            let selected = text.hasPrefix(">")
            if selected { text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces) }
            if let paren = text.range(of: "(current)") { text = String(text[..<paren.lowerBound]) }
            text = text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, !text.hasSuffix(":"), !text.hasPrefix("Search"),
                  text.first.map({ $0.isLetter || $0.isNumber }) == true else { continue }
            rows.append((text, selected))
        }
        return rows
    }
}

/// "Select model", like the Claude app: the models with the current one checked, and the effort.
struct ModelSheet: View {
    let models: [ChatFeed.ModelOption]
    let current: ChatFeed.ModelOption?
    let effort: String?
    let apply: (ChatFeed.ModelOption, String?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(models) { option in
                        Button {
                            // A new model keeps the effort if it has it, else takes its own default.
                            let keep = effort.flatMap { option.efforts.contains($0) ? $0 : nil }
                            apply(option, keep)
                            dismiss()
                        } label: {
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Text(option.name).font(.body)
                                        if let note = option.note {
                                            Text(note)
                                                .font(.caption.weight(.medium))
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3)
                                                .background(.quaternary, in: Capsule())
                                        }
                                    }
                                    if !option.description.isEmpty {
                                        Text(option.description).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 8)
                                if option.id == current?.id {
                                    Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(option.id == current?.id ? .isSelected : [])
                    }
                }
                if let current, !current.efforts.isEmpty {
                    Section {
                        #if os(macOS)
                        Picker("Effort", selection: Binding(
                            get: { effort ?? "" },
                            set: { apply(current, $0.isEmpty ? nil : $0); dismiss() }
                        )) {
                            Text("Default").tag("")
                            ForEach(current.efforts, id: \.self) { level in
                                Text(EffortName.display(level)).tag(level)
                            }
                        }
                        #else
                        NavigationLink {
                            List(current.efforts, id: \.self) { level in
                                Button {
                                    apply(current, level)
                                    dismiss()
                                } label: {
                                    HStack {
                                        Text(EffortName.display(level))
                                        Spacer()
                                        if level == effort {
                                            Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            .navigationTitle("Effort")
                            .inlineNavigationTitle()
                        } label: {
                            LabeledContent("Effort", value: effort.map(EffortName.display) ?? "Default")
                        }
                        #endif
                    }
                }
            }
            .navigationTitle("Model")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(width: 540, height: 520)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }
}
