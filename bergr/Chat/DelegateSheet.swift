import HerdrKit
import SwiftUI

/// `/delegate` and "Start Agent…": a worker agent from one of the machine's templates, started
/// under this chat's terminal (`terminal.run` with `parent`), so it nests there as a helper.
enum DelegateCommand {
    static let name = "/delegate"
    static let command = ChatFeed.Command(name: name, description: "Start a helper agent from a template")

    /// The draft is just the command (picked from the suggestions, or typed and followed by a space).
    static func triggered(_ draft: String) -> Bool {
        draft == name + " " || draft == name + "\n"
    }

    /// `terminal.run` for a template: the template name and the task as argv, never a shell line.
    static func request(template: String, task: String, cwd: String?, name: String?, parent: String) -> RunRequest {
        var request = RunRequest(argv: [template, task], cwd: cwd, name: name)
        // `machine/t7`: start it on that machine, under that terminal.
        if let slash = parent.lastIndex(of: "/") { request.on = String(parent[..<slash]) }
        request.parent = parent
        return request
    }

    /// What starting it came to, from `first_message` (nil: the core didn't say).
    enum Outcome: Equatable {
        case started(name: String, address: String)
        case undelivered(address: String, reason: String)
        /// The core said nothing about the task: started, but not known to have arrived.
        case unconfirmed(name: String, address: String)

        init(_ terminal: Terminal, template: String) {
            guard let first = terminal.firstMessage else {
                self = .unconfirmed(name: terminal.name ?? template, address: terminal.address)
                return
            }
            if !first.sent {
                self = .undelivered(address: terminal.address, reason: first.reason ?? "unknown")
            } else {
                self = .started(name: terminal.name ?? template, address: terminal.address)
            }
        }

        var text: String {
            switch self {
            case let .started(name, address): "Started \(name) · \(address)"
            case let .undelivered(_, reason): "Started, but the task wasn't delivered: \(reason)"
            case let .unconfirmed(name, address): "Started \(name) · \(address), couldn't confirm the task arrived"
            }
        }

        var address: String {
            switch self {
            case let .started(_, address), let .undelivered(address, _), let .unconfirmed(_, address): address
            }
        }
    }
}

struct DelegateSheet: View {
    let session: HostSession
    let parent: Terminal

    @Environment(\.dismiss) private var dismiss
    @State private var templates: [TemplateInfo] = []
    @State private var loaded = false
    @State private var template: String?
    @State private var task = ""
    @State private var cwd = ""
    @State private var name = ""
    @State private var starting = false
    @State private var outcome: DelegateCommand.Outcome?
    @State private var failure: String?

    private var usable: [TemplateInfo] { templates.filter { $0.error == nil } }
    private var selected: TemplateInfo? { usable.first { $0.name == template } }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var nameOK: Bool { trimmedName.isEmpty || HerdrCore.isValidTerminalName(trimmedName) }
    private var canStart: Bool {
        selected != nil && !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && nameOK && !starting && outcome == nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if !loaded {
                        ProgressView()
                    } else if usable.isEmpty {
                        Text("This machine has no templates (~/.config/herdr-core/templates).")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Template", selection: $template) {
                            ForEach(usable) { Text($0.name).tag(Optional($0.name)) }
                        }
                        .accessibilityIdentifier("delegate-template")
                    }
                } footer: {
                    if let selected {
                        VStack(alignment: .leading, spacing: 4) {
                            if !selected.description.isEmpty { Text(selected.description) }
                            Text("Runs \(selected.command), with the task as its first message.")
                                .font(.footnote.monospaced())
                        }
                    }
                }
                Section("Task") {
                    TextField("What should it do?", text: $task, axis: .vertical)
                        .lineLimit(3...8)
                        .accessibilityIdentifier("delegate-task")
                }
                Section {
                    TextField("Folder", text: $cwd)
                        .font(.body.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    TextField("Name (optional)", text: $name)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                } header: {
                    Text("Where")
                } footer: {
                    if !nameOK {
                        Text("1–32 of a–z, 0–9, - _ . (not like t7).").foregroundStyle(.red)
                    } else {
                        Text("Runs under \(parent.address) and reports back to it.")
                    }
                }
                if let outcome {
                    Section {
                        Label(outcome.text, systemImage: { if case .started = outcome { "checkmark.circle" } else { "exclamationmark.triangle" } }())
                            .accessibilityIdentifier("delegate-result")
                        Button("Open \(outcome.address)") { open(outcome.address) }
                    }
                }
                if let failure {
                    Section { Text(failure).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Start Agent")
            #if os(iOS)
            .inlineNavigationTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(outcome == nil ? "Cancel" : "Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if starting {
                        ProgressView()
                    } else if outcome == nil {
                        Button("Start", action: start).disabled(!canStart)
                    }
                }
            }
        }
        .task {
            cwd = parent.foreground?.cwd ?? parent.cwd
            templates = await session.templates()
            template = usable.first { $0.name.contains("worker") }?.name ?? usable.first?.name
            if session.host.isDemo, debugFlag("bergr.delegateSheet") { task = "Review the open changes and list problems" }
            loaded = true
        }
    }

    private func start() {
        guard let selected else { return }
        starting = true
        failure = nil
        let request = DelegateCommand.request(
            template: selected.name, task: task.trimmingCharacters(in: .whitespacesAndNewlines),
            cwd: cwd.isEmpty ? nil : cwd, name: trimmedName.isEmpty ? nil : trimmedName, parent: parent.address)
        Task {
            defer { starting = false }
            do {
                // Once: never resent, even when the core says the task didn't go in.
                outcome = DelegateCommand.Outcome(try await session.run(request), template: selected.name)
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func open(_ address: String) {
        dismiss()
        NotificationCenter.default.post(name: RestartCommand.openTerminal, object: nil,
                                        userInfo: ["host": session.host.id, "address": address])
    }
}

extension View {
    /// The Start Agent sheet for a chat's terminal; `-bergr.delegateSheet YES` opens it in the demo.
    func delegateSheet(isPresented: Binding<Bool>, session: HostSession?, terminal: Terminal?) -> some View {
        sheet(isPresented: isPresented) {
            if let session, let terminal { DelegateSheet(session: session, parent: terminal) }
        }
        .task {
            if session?.host.isDemo == true, debugFlag("bergr.delegateSheet") { isPresented.wrappedValue = true }
        }
    }
}
