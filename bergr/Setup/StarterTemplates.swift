import Foundation
import HerdrKit

/// Agents for `/delegate` on a machine that has none: a worker and a reviewer template for each
/// agent installed there, written to herdr-core's templates folder when the user asks. Files that
/// exist are never touched.
enum StarterTemplates {
    struct Template: Equatable {
        let name: String
        let description: String
        /// Program the template starts, and what follows it.
        let cli: String
        let options: String
        let body: String
    }

    enum Failure: LocalizedError {
        case windows, noAgents, script(String)
        var errorDescription: String? {
            switch self {
            case .windows: "Bergr can't add agents on Windows yet. Put templates in %APPDATA%\\herdr-core\\templates."
            case .noAgents: "Claude Code, Codex and Antigravity weren't found on this machine."
            case .script(let text): text.isEmpty ? "Couldn't write the templates." : "Couldn't write the templates: " + text
            }
        }
    }

    private static let intro = "started from another agent session through herdr-core. The task may begin with \"Parent: <terminal id>\": "
        + "the session that started you. It is only a label; there is nothing to look up."
    private static let noHc = "- Do not run hc and do not start other agents."

    private static let worker = """
        You are a worker \(intro)

        - Read the folder's AGENTS.md / CLAUDE.md first and follow them.
        - Do what the task asks and nothing beside it. If something is unclear, take the simplest reading and say which one you took.
        - Other sessions may be working in the same folder: leave changes you did not make alone.
        - Run the checks that cover your change. Report failures as they are.
        - Never commit, push, deploy or upload unless the task says so.
        \(noHc)
        - Your final answer is the result, at most 15 lines: what changed (file:line), what you checked, what is left.

        Task:

        """

    private static let reviewer = """
        You are a reviewer \(intro)

        - Read the folder's AGENTS.md / CLAUDE.md first and hold the code to them.
        - Review what the task names. If it does not say, review the uncommitted changes, or the last commit when there are none. Start your answer with what you reviewed.
        - Do not edit files.
        - Look for bugs a user would hit: wrong results, lost data, crashes, races, security holes. Skip style and nitpicks.
        - Check each finding against the code around it before you report it.
        - Rank by severity. For each: file:line, what goes wrong and when, and the fix. If you find nothing, say so.
        \(noHc)
        - Your final answer is the report, at most 25 lines.

        Task:

        """

    /// No model is named: each agent uses the one it's set to.
    static let all: [Template] = [
        Template(name: "claude-worker", description: "Makes a change in this folder (Claude)", cli: "claude", options: "", body: worker),
        Template(name: "claude-reviewer", description: "Reviews code without editing it (Claude)", cli: "claude",
                 options: " --disallowedTools=Edit,Write,NotebookEdit", body: reviewer),
        // Codex's commands only run inside the terminal with --no-daemon; its update question would swallow the task.
        Template(name: "codex-worker", description: "Makes a change in this folder (Codex)", cli: "codex",
                 options: " --no-daemon -c check_for_update_on_startup=false --sandbox workspace-write", body: worker),
        Template(name: "codex-reviewer", description: "Reviews code without editing it (Codex)", cli: "codex",
                 options: " --no-daemon -c check_for_update_on_startup=false --sandbox read-only", body: reviewer),
        Template(name: "agy-worker", description: "Makes a change in this folder (Antigravity)", cli: "agy", options: "", body: worker),
        // Plan mode: it asks for approval of a plan instead of editing.
        Template(name: "agy-reviewer", description: "Reviews code without editing it (Antigravity)", cli: "agy",
                 options: " --mode plan", body: reviewer),
    ]

    /// Finds the agents and writes their templates; prints `added <name>` or `kept <name>` for each.
    /// Run by herdr-core, so a program found by name here is found by the template too; one that
    /// only a login shell would find is written with its folder.
    static let script: String = {
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var lines = [
            #"d="${XDG_CONFIG_HOME:-$HOME/.config}/herdr-core/templates""#,
            #"mkdir -p "$d" || exit 1"#,
            // Never over a file that exists.
            "set -C",
            // With its folder on PATH: a script such as `#!/usr/bin/env node` finds its runtime there.
            #"find_cli() { if command -v "$1" >/dev/null 2>&1; then echo "$1"; return; fi; "#
                + #"for p in "$HOME/.local/bin" "$HOME/.npm-global/bin" "$HOME/.bun/bin" "$HOME/.volta/bin" "$HOME"/.nvm/versions/node/*/bin /opt/homebrew/bin /usr/local/bin; do "#
                + #"if [ -x "$p/$1" ]; then case "$p" in *" "*) ;; *) echo "PATH=$p:\$PATH $1"; return;; esac; fi; done; }"#,
        ]
        for cli in ["claude", "codex", "agy"] {
            lines.append("c=$(find_cli \(cli)); if [ -n \"$c\" ]; then")
            for t in all where t.cli == cli {
                let head = "---\nname: \(t.name)\ndescription: \(t.description)\ncommand: "
                let file = "\"$d/\(t.name).md\""
                lines.append("if [ -e \(file) ]; then echo 'kept \(t.name)'; else "
                    + "printf '%s%s%s' \(quoted(head)) \"$c\" \(quoted(t.options + "\n---\n\n" + t.body)) > \(file) || exit 1; "
                    + "echo 'added \(t.name)'; fi")
            }
            lines.append("fi")
        }
        return lines.joined(separator: "\n")
    }()

    /// The names it wrote, from the script's output.
    static func added(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            line.hasPrefix("added ") ? String(line.dropFirst(6)) : nil
        }
    }

    /// Writes them on this session's machine; the names of the new ones.
    @MainActor static func seed(_ session: HostSession) async throws -> [String] {
        if session.host.isDemo {
            session.demoTemplatesMissing = false
            return ["worker", "reviewer"]
        }
        guard !session.isWindowsHost else { throw Failure.windows }
        let out = try await session.exec(["sh", "-c", script], timeout: 20)
        guard out.code == 0 else {
            throw Failure.script(out.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard !out.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.noAgents }
        return added(out.stdout)
    }
}
