import PassRatCore
import SwiftUI

struct AgentsView: View {
    @ObservedObject var model: AppModel
    @State private var adding = false
    @State private var doomed: Agent?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let ask = model.access { request(ask) }
                if let ask = model.link { LinkBox(model: model, ask: ask).id(ask.id + ask.project) }
                HStack(alignment: .top) {
                    words("An agent sees the names of the secrets you allow here, never their values. It can use them in a command, and you approve that command first.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Add Agent…") { adding = true }
                }
                ForEach(model.allowed) { item in
                    GroupBox {
                        HStack {
                            VStack(alignment: .leading) {
                                Text("Allowed until \(item.until.formatted(date: .omitted, time: .shortened))").font(.headline)
                                Text(item.key.command.shown).font(.caption.monospaced()).lineLimit(3)
                            }
                            Spacer()
                            Button("Stop") { model.service.allowances.drop { key, _ in key == item.key } }
                        }.padding(4)
                    }
                }
                if !model.links.isEmpty {
                    GroupBox("Linked Claude projects") {
                        ForEach(model.links) { link in
                            HStack {
                                Text("\(link.name) uses \(model.projects.first { $0.id == link.project }?.name ?? "a deleted project")")
                                Spacer()
                                Button("Unlink") { model.attempt { try model.service.book.unlink(id: link.id) } }
                            }.padding(4)
                        }
                    }
                }
                ForEach(model.agents) { AgentBox(model: model, agent: $0, remove: { doomed = $0 }) }
            }.padding(16)
        }
        .sheet(isPresented: $adding) { AddAgentView(model: model) }
        .alert("Remove this agent?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed) { agent in
            Button("Remove", role: .destructive) { model.attempt { try model.service.book.remove(id: agent.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\($0.name) can't use PassRat from now on.") }
    }

    private func request(_ ask: AccessAsk) -> some View {
        let project = model.projects.first { $0.name.lowercased() == ask.project.lowercased() }
        let known = project?.environments.contains(ask.environment) == true
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(ask.agent) asks for \(ask.project), \(ask.environment)").font(.headline)
                if !ask.reason.isEmpty { words("Its reason: “\(ask.reason)”") }
                if !known { words("You have no project and environment with those names.").foregroundStyle(.secondary) }
                HStack {
                    Spacer()
                    Button("Don't Allow") { model.access = nil }
                    if let project, known {
                        Button("Allow…") {
                            model.approve("let \(ask.agent) use the secrets of \(project.name), \(ask.environment)") { _ in
                                let now = model.service.book.agents.first { $0.id == ask.agentID }?.grants[project.id] ?? []
                                try model.service.book.setGrant(agent: ask.agentID, project: project.id, environments: now.union([ask.environment]))
                                DispatchQueue.main.async { model.access = nil }
                            }
                        }
                    }
                }
            }.padding(4)
        }
    }
}

/// Claude asked to link the Claude project it works in.
struct LinkBox: View {
    @ObservedObject var model: AppModel
    let ask: LinkAsk
    @State private var chosen = ""
    @State private var environments: Set<String>?

    private var project: Project? { model.projects.first { $0.id == chosen } ?? model.projects.first { $0.name.lowercased() == ask.project.lowercased() } ?? model.projects.first }
    private func granted(_ project: Project) -> Set<String> { model.agents.first { $0.id == ask.agentID }?.grants[project.id] ?? [] }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("Link the Claude project “\(ask.name)”").font(.headline)
                if let project {
                    let ticked = environments ?? granted(project)
                    words("Claude then uses this PassRat project when it works there, without asking which one.")
                    Picker("PassRat project", selection: Binding(get: { project.id }, set: { chosen = $0; environments = nil })) { ForEach(model.projects) { Text($0.name).tag($0.id) } }.fixedSize()
                    HStack(spacing: 14) {
                        Text("\(ask.agent) may use")
                        ForEach(project.environments, id: \.self) { name in
                            Toggle(name, isOn: Binding(get: { ticked.contains(name) }, set: { environments = $0 ? ticked.union([name]) : ticked.subtracting([name]) }))
                        }
                    }
                    words("This holds for all \(ask.agent) sessions on this Mac, not only in that Claude project. You still approve each command.").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Spacer()
                        Button("Not Now") { model.link = nil }
                        Button("Link…") {
                            model.approve("link \(ask.name) to \(project.name)") { _ in
                                try model.service.book.link(ClaudeLink(id: ask.id, name: ask.name, project: project.id), agent: ask.agentID, environments: ticked)
                                DispatchQueue.main.async { model.link = nil }
                            }
                        }.disabled(ticked.isEmpty)
                    }
                } else {
                    words("Make a project under Projects first. This box stays here.")
                    HStack { Spacer(); Button("Not Now") { model.link = nil } }
                }
            }.padding(4).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct AgentBox: View {
    @ObservedObject var model: AppModel
    let agent: Agent
    let remove: (Agent) -> Void

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading) {
                        Text(agent.name).font(.headline)
                        Text((agent.id == Agent.claude ? "The connection PassRat set up. All Claude sessions on this Mac use it. " : "") + (agent.lastUsed.map { "Last used \($0.formatted(.relative(presentation: .named)))." } ?? "Not used for projects yet."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if agent.id != Agent.claude { Button("Remove…") { remove(agent) } }
                }
                if agent.id != Agent.claude {
                    Toggle("May list logins and ask to fill them", isOn: Binding(get: { agent.logins }, set: { on in
                        if on { model.approve("let \(agent.name) use your logins") { _ in try model.service.book.setLogins(agent: agent.id, true) } } else {
                            model.attempt { try model.service.book.setLogins(agent: agent.id, false) }
                        }
                    }))
                }
                if model.projects.isEmpty { Text("Make a project first, then choose here who may use it.").foregroundStyle(.secondary) }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(model.projects) { project in
                        GridRow {
                            Text(project.name)
                            HStack(spacing: 14) { ForEach(project.environments, id: \.self) { environment in Toggle(environment, isOn: grant(project, environment)) } }
                        }
                    }
                }
            }.padding(4).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Giving access needs Touch ID. Taking it away works at once.
    private func grant(_ project: Project, _ environment: String) -> Binding<Bool> {
        let book = model.service.book, id = agent.id
        func now() -> Set<String> { book.agents.first { $0.id == id }?.grants[project.id] ?? [] }
        return Binding(get: { agent.grants[project.id]?.contains(environment) == true }, set: { on in
            if on {
                model.approve("let \(agent.name) use the secrets of \(project.name), \(environment)") { _ in try book.setGrant(agent: id, project: project.id, environments: now().union([environment])) }
            } else { model.attempt { try book.setGrant(agent: id, project: project.id, environments: now().subtracting([environment])) } }
        })
    }
}

private struct AddAgentView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var token = ""
    @State private var problem = ""

    private var program: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/PassRat").path }
    private var short: String { name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined() }
    private var command: String { "claude mcp add passrat-\(short) -e PASSRAT_AGENT=\(token) -- \(program) mcp" }
    private var json: String { "{\n  \"mcpServers\": {\n    \"passrat\": {\n      \"command\": \"\(program)\",\n      \"args\": [\"mcp\"],\n      \"env\": { \"PASSRAT_AGENT\": \"\(token)\" }\n    }\n  }\n}" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(token.isEmpty ? "Add an agent" : "Connect \(name)").font(.headline)
            if token.isEmpty {
                words("Give each agent its own name, so you can choose its projects and remove it later. It starts without access to anything.")
                TextField("Name", text: $name, prompt: Text("Backend helper"))
                if !problem.isEmpty { words(problem).foregroundStyle(.red) }
                HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Button("Add", action: add).keyboardShortcut(.defaultAction).disabled(name.isEmpty) }
            } else {
                words("For Claude Code, run this in the folder of the project. For any other app that uses MCP servers, add the settings below it. This is shown once.")
                code(command)
                code(json)
                words("The token only says which agent is asking. Other programs you run on this Mac could read it from that app's settings, so you still approve each command.").font(.caption).foregroundStyle(.secondary)
                HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            }
        }.padding(20).frame(width: 520)
    }

    private func code(_ text: String) -> some View {
        HStack(alignment: .top) {
            Text(text).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
        }.padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    private func add() {
        do { token = try model.service.book.add(name: name).token; model.reload() } catch { problem = "Give the agent a name of at most 60 characters." }
    }
}

/// An agent wants to run a command. Nothing runs without a click here and Touch ID after it.
struct RunView: View {
    let ask: RunAsk
    let answer: (RunAnswer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            words("\(ask.agent) wants to run a command with your secrets").font(.headline)
            ScrollView { Text(ask.command.shown).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(8) }
                .frame(minHeight: 60, maxHeight: 220).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                line("Folder", ask.command.folder)
                line("Project", "\(ask.project), \(ask.environment)")
                line("Gets", ask.names.joined(separator: ", "))
                line("At most", "\(ask.seconds) seconds")
            }
            words("The command can do anything with these values. PassRat hides them in the output, but can't stop a command that saves them, changes them or sends them somewhere. Deny it if you don't know what it does.").foregroundStyle(.secondary)
            HStack {
                Button("Deny") { answer(.deny) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Allow for 1 Hour…") { answer(.hour) }.help("Only this exact command, in this folder. A script file it starts could change in the meantime.")
                Button("Allow Once…") { answer(.once) }
            }
        }.padding(20).frame(width: 560)
    }

    private func line(_ title: String, _ text: String) -> some View { GridRow { Text(title).foregroundStyle(.secondary); words(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) } }
}
