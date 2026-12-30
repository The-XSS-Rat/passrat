import AppKit
import LocalAuthentication
import PassRatCore

/// An agent asks for a project it may not use yet. The names are its own words, so they can be anything.
struct AccessAsk: Equatable { let agentID, agent, project, environment, reason: String }

/// Claude asks to link the Claude project it works in. The person picks what it is linked to.
struct LinkAsk: Equatable { let agentID, agent, id, name, project: String }

/// A command that waits for the person.
struct RunAsk {
    let agent, project, environment: String
    let names: [String]
    let command: Command
    let seconds: Int
}
enum RunAnswer { case deny, once, hour, tooLate }

/// Commands the person allowed for an hour. The values are only in memory and are dropped when the hour is over, the
/// Mac locks or sleeps, or anything about the agent, its access or the secret changes.
final class Allowances {
    struct Key: Hashable { let agent, project, environment: String; let secrets: [String]; let command: Command }
    struct Item: Identifiable { let key: Key; let until: Date; var id: Key { key } }
    private var items: [Key: (values: [String: String], until: Date)] = [:]
    private let lock = NSLock()
    var changed: (() -> Void)?

    var all: [Item] { lock.withLock { items.filter { $0.value.until > Date() }.map { Item(key: $0.key, until: $0.value.until) } }.sorted { $0.until < $1.until } }

    func values(_ key: Key) -> [String: String]? { lock.withLock { items[key].flatMap { $0.until > Date() ? $0.values : nil } } }

    func keep(_ key: Key, _ values: [String: String], for time: TimeInterval = 3600) {
        lock.withLock { items[key] = (values, Date().addingTimeInterval(time)) }
        DispatchQueue.global().asyncAfter(deadline: .now() + time + 1) { [weak self] in self?.drop { _, until in until <= Date() } }
        changed?()
    }
    func drop(where matches: (Key, Date) -> Bool = { _, _ in true }) {
        let count = lock.withLock { () -> Int in
            let before = items.count
            items = items.filter { !matches($0.key, $0.value.until) }
            return before - items.count
        }
        if count > 0 { changed?() }
    }
}

/// Projects and their secrets, for agents. A reply has names and a command's output with the values taken out.
extension Service {
    func handleProjects(_ request: Request, _ agent: Agent) -> Reply {
        book.used(agent: agent.id)
        switch request.action {
        case "projects":
            let mine = vault.projects.compactMap { project in agent.grants[project.id].map { "- \(project.name): \($0.sorted().joined(separator: ", "))" } }
            if let link = book.links.first(where: { $0.id == request.claude }), let project = vault.projects.first(where: { $0.id == link.project }) {
                guard let allowed = agent.grants[project.id] else {
                    return Reply(ok: true, message: "This Claude project is linked to \(project.name), but this agent may not use it. Call request_access with that name.")
                }
                return Reply(ok: true, message: "This Claude project is linked to:\n- \(project.name): \(allowed.sorted().joined(separator: ", "))\nUse that one unless the person names another."
                    + (mine.count > 1 ? "\n\nOther projects this agent may use:\n" + mine.filter { !$0.hasPrefix("- \(project.name): ") }.joined(separator: "\n") : ""))
            }
            return Reply(ok: true, message: mine.isEmpty ? "This agent may not use any project yet. Call request_access with the name of the project." : "Projects this agent may use:\n" + mine.joined(separator: "\n"))
        case "link":
            let name = clean(request.name, 60).trimmingCharacters(in: .whitespaces)
            guard let id = request.claude, ClaudeLink.isID(id), !name.isEmpty else { return Reply(ok: false, message: "Give the id and the name of the Claude project you work in. If you don't have them, you aren't in a Claude project.") }
            let ask = LinkAsk(agentID: agent.id, agent: agent.name, id: id, name: name, project: clean(request.project, 60))
            DispatchQueue.main.async { self.showLink?(ask) }
            return Reply(ok: true, message: "PassRat shows the person a box to link this Claude project. They choose the project and environments there. Call list_projects with the same id later to see the result.")
        case "access":
            let ask = AccessAsk(agentID: agent.id, agent: agent.name, project: clean(request.project, 60), environment: clean(request.environment, 40), reason: clean(request.reason, 200))
            DispatchQueue.main.async { self.showAccess?(ask) }
            // The same answer whether the project exists or not.
            return Reply(ok: true, message: "PassRat shows the request to the person. If they allow it, the project appears in list_projects.")
        case "secrets", "secret", "run", "import": break
        default: return Reply(ok: false, message: "Unknown request.")
        }
        guard let project = granted(request, agent), let environment = request.environment else {
            return Reply(ok: false, message: "This agent may not use that project and environment, or they don't exist. Call list_projects to see what it may use, or request_access to ask the person.")
        }
        if project.received, ["secret", "import"].contains(request.action) {
            return Reply(ok: false, message: "Another device shares \(project.name) with this Mac, so nothing can be added here. The person adds it on that device.")
        }
        switch request.action {
        case "secrets":
            let secrets = vault.secrets(project: project.id, environment: environment)
            let lines = secrets.map { "- \($0.name)\($0.twoVersions ? " (two values exist, the person has to choose one in PassRat)" : $0.ready ? "" : " (waiting for approval on another Mac)")" }
            let empty = vault.wanted(project: project.id).filter { $0.environment == environment }.map { "- \($0.name) (no value yet, the person has to add it)" }
            return Reply(ok: true, message: secrets.isEmpty && empty.isEmpty ? "No secrets in \(project.name), \(environment) yet." : "\(project.name), \(environment):\n" + (Array(Set(lines)).sorted() + empty).joined(separator: "\n"))
        case "secret":
            guard let name = request.name, Secret.isName(name) else { return Reply(ok: false, message: PassRatError.badSecretName.localizedDescription) }
            let shown = DispatchQueue.main.sync { showSecretBox?(project, environment, name, agent.name) ?? false }
            return shown ? Reply(ok: true, message: "The entry box for \(name) is open on the person's Mac. Call list_secrets later to see whether it was saved.")
                : Reply(ok: false, message: "An entry box is already open. The person needs to finish or close it first.")
        case "import": return importSecrets(request, agent, project, environment)
        default: return run(request, agent, project, environment)
        }
    }

    /// An agent's own words, made safe to show.
    func clean(_ text: String?, _ most: Int) -> String { String((text ?? "").prefix(most)).unicodeScalars.filter { Vault.isPlain($0) }.map(String.init).joined() }

    private func granted(_ request: Request, _ agent: Agent) -> Project? {
        guard let name = request.project?.lowercased(), let environment = request.environment else { return nil }
        return vault.projects.first { ($0.name.lowercased() == name || $0.id == name) && agent.grants[$0.id]?.contains(environment) == true }
    }

    private func run(_ request: Request, _ agent: Agent, _ project: Project, _ environment: String) -> Reply {
        let command: Command
        do { command = try Command(request.command ?? [], folder: request.folder ?? "", path: request.path ?? "") } catch { return Reply(ok: false, message: error.localizedDescription) }
        let names = Array(Set(request.names ?? [])).sorted()
        guard !names.isEmpty else { return Reply(ok: false, message: "Name the secrets the command needs.") }
        if let bad = names.first(where: { !Runner.isAllowed($0) }) { return Reply(ok: false, message: "\(bad) can't be set for a command, because it changes how programs run.") }
        func find() -> [Secret] { vault.secrets(project: project.id, environment: environment).filter { names.contains($0.name) } }
        let secrets = find(), missing = names.filter { name in !secrets.contains { $0.name == name } }
        guard missing.isEmpty else { return Reply(ok: false, message: "Not in \(project.name), \(environment): \(missing.joined(separator: ", ")). Call request_secret to have the person add it.") }
        guard secrets.allSatisfy({ $0.ready && !$0.twoVersions }) else { return Reply(ok: false, message: "One of these secrets has two values or waits for another Mac. The person can sort it out in PassRat.") }

        let seconds = min(max(request.seconds ?? 120, 1), 600)
        let key = Allowances.Key(agent: agent.id, project: project.id, environment: environment, secrets: secrets.map(\.id).sorted(), command: command)
        var values = allowances.values(key)
        func note(_ what: String, _ ok: Bool) { log.add(Activity(agent: agent.name, what: Runner.hide(Array((values ?? [:]).values), in: "\(what): \(command.shown)"), project: project.name, environment: environment, ok: ok)) }
        if values == nil {
            guard asking.try() else { return Reply(ok: false, message: "Another command is waiting for approval.") }
            defer { asking.unlock() }
            let answer = askToRun?(RunAsk(agent: agent.name, project: project.name, environment: environment, names: names, command: command, seconds: seconds)) ?? .deny
            guard answer == .once || answer == .hour else {
                note("Not approved", false)
                return Reply(ok: false, message: answer == .deny ? "The person did not approve this command. Ask them before trying again." : "Nobody approved this command within two minutes. Ask the person before trying again.")
            }
            let context = LAContext()
            context.localizedReason = "let \(agent.name) run \(URL(fileURLWithPath: command.program).lastPathComponent) with \(names.count == 1 ? names[0] : "\(names.count) secrets") from \(project.name), \(environment)"
            let timeout = DispatchWorkItem { context.invalidate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + patience.run, execute: timeout)
            defer { timeout.cancel(); context.invalidate() }
            guard let opened = try? vault.openSecrets(ids: secrets.map(\.id), context: context) else {
                note("Not approved", false)
                return Reply(ok: false, message: "Nothing ran: Touch ID was not given, or a secret could not be opened. Ask the person before trying again.")
            }
            // Access can be taken away while this waits.
            guard let now = book.agents.first(where: { $0.id == agent.id }), granted(request, now) != nil, find().map(\.id) == secrets.map(\.id) else {
                return Reply(ok: false, message: "Something changed while this waited, so nothing ran.")
            }
            if answer == .hour { allowances.keep(key, opened) }
            values = opened
        }
        do {
            let result = try Runner.run(command, secrets: values!, timeout: TimeInterval(seconds))
            note("Ran with \(names.joined(separator: ", "))", result.status == 0)
            let head = result.timedOut ? "Stopped after \(seconds) seconds." : "Exit code \(result.status)."
            return Reply(ok: true, message: result.output.isEmpty ? head + " No output." : head + "\n\n" + result.output)
        } catch {
            note("Couldn't start", false)
            return Reply(ok: false, message: "The command could not be started.")
        }
    }
}
