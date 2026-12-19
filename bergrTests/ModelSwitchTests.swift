import Testing
@testable import bergr

struct ModelSwitchTests {
    // Antigravity CLI 1.5.2's status line and /model screen, as captured on a real machine.
    let agyScreen = [
        "> /model",
        "  ⎿  Model set to Gemini 4 Argon (Medium)",
        "? for shortcuts                                accept-edits · Gemini 4 Argon · medium",
    ]

    @Test func readsAntigravityStatusLine() throws {
        let status = try #require(AntigravityStatus.read(agyScreen))
        #expect(status.model == "Gemini 4 Argon")
        #expect(status.effort == "medium")
    }

    // Antigravity CLI 1.6.1: new model names (one without a vendor word) and an xhigh effort.
    @Test @MainActor func readsAntigravity161StatusLine() throws {
        let helium = try #require(AntigravityStatus.read(["? for shortcuts      auto · Gemini Helium · medium"]))
        #expect(helium.model == "Gemini Helium" && helium.effort == "medium")
        let opus = try #require(AntigravityStatus.read(["esc to cancel     plan · Claude Opus 5.5 · high"]))
        #expect(opus.model == "Claude Opus 5.5" && opus.effort == "high")
        #expect(PermissionModes.current(.antigravity, in: ["? for shortcuts   auto · Gemini Neon · xhigh"]) == "Auto")
        #expect(AntigravityStatus.read(["  ↑/↓ Navigate · enter Select · tab Complete"]) == nil)
        #expect(AntigravityStatus.read(["Risk · high"]) == nil)
        let orch = try #require(AntigravityStatus.read(["? for shortcuts      auto · Orchestrator · Gemini Carbon · high"]))
        #expect(orch.model == "Orchestrator (Carbon)" && orch.effort == nil)
        let orchDefault = try #require(AntigravityStatus.read(["? for shortcuts      Orchestrator · Gemini Neon · high"]))
        #expect(orchDefault.model == "Orchestrator (Neon)")
        #expect(PermissionModes.current(.antigravity, in: ["? for shortcuts   auto · Orchestrator · Gemini Carbon · high"]) == "Auto")
        #expect(AntigravityStatus.split("Orchestrator (Neon)") == ("Orchestrator", "Neon"))
        #expect(AntigravityStatus.planner(["▸ Planner   ◂ [Gemini Carbon] ▸      2 of 3    Effort"]) == "Gemini Carbon")
        #expect(AntigravityStatus.read(["  The plan · step two · high"]) == nil)
    }

    @Test func antigravity161PickerRows() {
        let screen = [
            "Switch Model", "", "  Search:", "          ────────────────────", "",
            "  Gemini Neon", "  Gemini Carbon", "> Gemini Helium     (current)", "  Gemini Hydrogen",
            "  Orchestrator", "  Claude Opus 5.5", "  Claude Sonnet 5.5", "",
            "  Effort  ◂      ●━━━━━━━━━━◉──────────○──────────○      ▸",
            "                low      medium      high       xhigh",
        ]
        let rows = AntigravityStatus.pickerRows(screen)
        #expect(rows.map(\.name) == ["Gemini Neon", "Gemini Carbon", "Gemini Helium", "Gemini Hydrogen",
                                     "Orchestrator", "Claude Opus 5.5", "Claude Sonnet 5.5"])
        #expect(rows.firstIndex(where: \.selected) == 2)
    }

    @Test func ignoresLinesWithoutAModel() {
        #expect(AntigravityStatus.read(["a · b", "nothing here"]) == nil)
    }

    @Test func codexModelReadsCurrentFooterInsteadOfEarlierOutput() throws {
        let lines = [
            "GPT-6.1-Sol medium · /tmp · Approve for me",
            "  GPT-6.2-Sol low · ~/src · Fix Claude login prompt",
            "  granular · 5h 94% left · weekly 94% left",
        ]
        let status = try #require(CodexModelStatus.read(lines))
        #expect(status.model == "GPT-6.2-Sol")
        #expect(status.effort == "low")
        #expect(CodexModelStatus.read(["› 1. GPT-6.2-Sol (current)", "enter select · esc back"]) == nil)
    }

    // The model picker is a numbered list with the current model marked.
    @Test func codexPickerParses() {
        let lines = [
            "  Select Model and Effort",
            "› 1. GPT-6.1-Sol (current)  Latest workhorse model for coding and everyday work.",
            "  2. GPT-6-Astra            Frontier intelligence for the most demanding work.",
            "  3. GPT-6.1 Terra          GPT-6.1 Terra Codex model.",
            "  4. GPT-6-Sol              Previous generation workhorse model.",
            "  enter select · esc back",
        ]
        let choices = AnswerParser.choices(in: lines)
        #expect(choices.count == 4)
        #expect(choices.first?.selected == true)
        let sol = choices.first { $0.label.lowercased().hasPrefix("gpt-6-sol ") }
        #expect(sol?.number == 4)
        #expect(AnswerParser.steps(to: sol!, in: choices) == 3)
    }

    @Test func effortNames() {
        #expect(EffortName.display("xhigh") == "Extra high")
        #expect(EffortName.display("medium") == "Medium")
    }
}

@MainActor
struct PermissionModeTests {
    // Status lines captured from each agent on a real machine.
    @Test func claude() {
        #expect(PermissionModes.current(.claude, in: ["  ⏵⏵ auto mode on (shift+tab to cycle) · install gh"]) == "Auto")
        #expect(PermissionModes.current(.claude, in: ["  ⏸ manual mode on · install gh for PR status"]) == "Manual")
        #expect(PermissionModes.current(.claude, in: ["  ⏵⏵ accept edits on (shift+tab to cycle)"]) == "Accept edits")
        #expect(PermissionModes.current(.claude, in: ["  ⏸ plan mode on (shift+tab to cycle)"]) == "Plan")
    }

    @Test func codex() {
        let line = "  GPT-6.1-Sol medium · /tmp · Approve for me · 5h 100% left · weekly 95% left"
        #expect(PermissionModes.current(.codex, in: [line]) == "Approve for me")
    }

    @Test func antigravity() {
        #expect(PermissionModes.current(.antigravity, in: ["? for shortcuts      accept-edits · Gemini 4 Argon · medium"]) == "Accept edits")
        #expect(PermissionModes.current(.antigravity, in: ["? for shortcuts          plan · Gemini 4 Argon · medium"]) == "Plan")
        #expect(PermissionModes.current(.antigravity, in: ["? for shortcuts               Gemini 4 Argon · medium"]) == "Default")
    }
}
