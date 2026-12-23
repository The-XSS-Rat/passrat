import CryptoKit
import Foundation

/// A program, such as Claude, that may use some projects. It proves who it is with a random token in its own
/// settings. Other software running as the same person could copy that token, so it only decides what can be
/// asked for. Using a value still needs the person each time.
public struct Agent: Codable, Equatable, Identifiable {
    /// Claude's connection that PassRat sets up itself, without a token.
    public static let claude = "claude"

    public let id: String
    public internal(set) var name: String
    var tokenHash: Data?
    /// Environments it may use, for each project id.
    public internal(set) var grants: [String: Set<String>] = [:]
    /// May list logins, open the entry box and ask for a fill.
    public internal(set) var logins: Bool
    public internal(set) var lastUsed: Date?
}

/// A project in the Claude app that belongs with one of the vault's projects. Claude tells its own project's id, which
/// PassRat can't check, so a link only says which project to use. What may be used is still up to `grants`.
public struct ClaudeLink: Codable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// The id of the project in the vault.
    public let project: String
    public init(id: String, name: String, project: String) { self.id = id; self.name = name; self.project = project }
    public static func isID(_ text: String) -> Bool { text.range(of: "^[A-Za-z0-9_-]{4,100}$", options: .regularExpression) != nil }
}

/// The agents on this Mac. They don't sync: each Mac decides for itself.
public final class AgentBook {
    private struct File: Codable, Equatable { var agents: [Agent]; var links: [ClaudeLink]? }
    private let url: URL
    private let lock = NSLock()
    private var file: File
    public var changed: (() -> Void)?

    public init(directory: URL) {
        url = directory.appendingPathComponent("agents.json")
        file = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(File.self, from: $0) } ?? File(agents: [])
        if !file.agents.contains(where: { $0.id == Agent.claude }) { file.agents.insert(Agent(id: Agent.claude, name: "Claude", logins: true), at: 0) }
    }

    public var agents: [Agent] { lock.withLock { file.agents } }

    public var links: [ClaudeLink] { lock.withLock { file.links ?? [] } }

    /// Without a token it is the built-in Claude connection. A wrong or removed token is nobody.
    public func agent(token: String?) -> Agent? {
        guard let token, !token.isEmpty else { return agents.first { $0.id == Agent.claude } }
        let hash = Data(SHA256.hash(data: Data(token.utf8)))
        return agents.first { $0.tokenHash == hash }
    }

    /// The token is returned once and only its hash is kept.
    public func add(name: String) throws -> (agent: Agent, token: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Project.isName(name) else { throw PassRatError.badProjectName }
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let agent = Agent(id: UUID().uuidString.lowercased(), name: name, tokenHash: Data(SHA256.hash(data: Data(token.utf8))), logins: false)
        try change { $0.append(agent) }
        return (agent, token)
    }

    public func remove(id: String) throws { try change { $0.removeAll { $0.id == id && $0.id != Agent.claude } } }

    public func setGrant(agent: String, project: String, environments: Set<String>) throws {
        try edit(agent) { $0.grants[project] = environments.isEmpty ? nil : environments }
    }

    /// Links a Claude project and gives Claude these environments, in one go. An earlier link of that Claude project is replaced.
    public func link(_ link: ClaudeLink, agent: String, environments: Set<String>) throws {
        guard ClaudeLink.isID(link.id), Project.isName(link.name) else { throw PassRatError.badProjectName }
        try changeFile { file in
            file.links = (file.links ?? []).filter { $0.id != link.id } + [link]
            if let index = file.agents.firstIndex(where: { $0.id == agent }) { file.agents[index].grants[link.project] = environments.isEmpty ? nil : environments }
        }
    }
    public func unlink(id: String) throws { try changeFile { $0.links?.removeAll { $0.id == id } } }

    public func setLogins(agent: String, _ allowed: Bool) throws { try edit(agent) { $0.logins = allowed || $0.id == Agent.claude } }
    public func used(agent: String) { try? edit(agent) { $0.lastUsed = Date() } }

    private func edit(_ id: String, _ work: (inout Agent) -> Void) throws { try change { all in if let index = all.firstIndex(where: { $0.id == id }) { work(&all[index]) } } }

    private func change(_ work: (inout [Agent]) -> Void) throws { try changeFile { work(&$0.agents) } }

    private func changeFile(_ work: (inout File) -> Void) throws {
        try lock.withLock {
            var next = file
            work(&next)
            guard next != file else { return }
            try Vault.writePrivate(try JSONEncoder().encode(next), to: url)
            file = next
        }
        changed?()
    }
}

/// What agents did, newest last. Names and commands only.
public struct Activity: Codable, Equatable, Identifiable {
    public var id = UUID()
    public let at: Date
    public let agent, what: String
    public let project, environment: String?
    public let ok: Bool
    public init(agent: String, what: String, project: String? = nil, environment: String? = nil, ok: Bool) {
        at = Date(); self.agent = agent; self.what = String(what.prefix(500)); self.project = project; self.environment = environment; self.ok = ok
    }
}

public final class ActivityLog {
    private let url: URL
    private let lock = NSLock()
    private var items: [Activity]
    public var changed: (() -> Void)?

    public init(directory: URL) {
        url = directory.appendingPathComponent("activity.json")
        items = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([Activity].self, from: $0) } ?? []
    }
    public var all: [Activity] { lock.withLock { items } }
    public func add(_ item: Activity) {
        lock.withLock {
            items = (items + [item]).suffix(1000)
            if let data = try? JSONEncoder().encode(items) { try? Vault.writePrivate(data, to: url) }
        }
        changed?()
    }
    public func clear() { lock.withLock { items = []; try? FileManager.default.removeItem(at: url) }; changed?() }
}
