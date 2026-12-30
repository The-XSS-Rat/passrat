import CryptoKit
import Foundation
import LocalAuthentication

/// A project has its own secrets, kept apart per environment.
public struct Project: Codable, Equatable, Identifiable {
    public let id: String
    public internal(set) var name: String
    public internal(set) var environments: [String]
    var changedAt: Date
    var changedOn: String
    /// Shared with this device by another one, so it can't be changed here. Never written to a file.
    public internal(set) var received = false
    private enum CodingKeys: String, CodingKey { case id, name, environments, changedAt, changedOn }

    public static let usualEnvironments = ["dev", "staging", "prod"]

    var isValid: Bool { Self.isName(name) && environments.allSatisfy(Self.isEnvironment) && environments.count <= 50 }
    /// When both Macs changed a project, the last change counts.
    func isNewer(than other: Project) -> Bool { (changedAt, changedOn) > (other.changedAt, other.changedOn) }

    static func isName(_ text: String) -> Bool { !text.isEmpty && text.count <= 60 && Vault.isShowable(text) && text == text.trimmingCharacters(in: .whitespaces) }
    public static func isEnvironment(_ text: String) -> Bool { text.range(of: "^[A-Za-z0-9_.-]{1,40}$", options: .regularExpression) != nil }
}

/// What an agent may see about a secret. There is no value in this type.
public struct Secret: Equatable, Identifiable {
    public let id: String
    public let project: String
    public let environment: String
    public let name: String
    public let savedOn: String
    public let savedAt: Date
    /// False until another Mac has approved this one.
    public let ready: Bool
    /// Two Macs saved different values for this secret. The person has to choose.
    public let twoVersions: Bool
    /// Someone who no longer has access could open this value. It should be replaced.
    public let exposed: Bool
    /// Shared with this device by another one.
    public var received = false

    /// Stands for this one secret when it is shared by itself. It stays the same when the value is replaced.
    public var scope: String { Self.scope(project, environment, name) }
    static func scope(_ project: String, _ environment: String, _ name: String) -> String { "\(project)/\(environment)/\(name)" }

    /// The same names Keysquid accepts, which all work as environment variables.
    public static func isName(_ text: String) -> Bool { text.range(of: "^[A-Za-z_][A-Za-z0-9_.-]{0,127}$", options: .regularExpression) != nil }
}

struct SealedSecret: Sealed {
    let id: String
    let project: String
    let environment: String
    let name: String
    let savedOn: String
    let savedAt: Date
    var seals: [String: Seal]

    var scopes: [String] { [project, Secret.scope(project, environment, name)] }
    var boundParts: [String] { ["secret", id, project, environment, name] }
    var isValid: Bool { Secret.isName(name) && Project.isEnvironment(environment) && Vault.isShowable(savedOn) && Vault.isShowable(project) }
    func isSame(as other: SealedSecret) -> Bool { project == other.project && environment == other.environment && name == other.name }
}

extension Vault.File {
    /// Adds the environment to the project when it isn't there yet.
    mutating func include(_ environment: String, in project: String) throws {
        guard let index = projects.firstIndex(where: { $0.id == project }) else { throw PassRatError.notFound }
        guard !projects[index].environments.contains(environment) else { return }
        projects[index].environments.append(environment)
        projects[index].changedAt = max(Date(), projects[index].changedAt.addingTimeInterval(0.001))
        projects[index].changedOn = mac
    }
}

extension Vault {
    public var projects: [Project] {
        let file = contents
        let theirs = (file.received?.projects ?? []).filter { project in !file.projects.contains { $0.id == project.id } }.map { project in
            var project = project
            project.received = true
            return project
        }
        return (file.projects + theirs).map { project in
            // An environment another Mac still has secrets in is shown, even when the list lost it.
            var project = project
            for name in file.allSecrets.filter({ $0.project == project.id }).map(\.environment) where !project.environments.contains(name) { project.environments.append(name) }
            return project
        }.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }

    public func project(id: String) -> Project? { projects.first { $0.id == id } }

    public func secrets(project: String, environment: String? = nil) -> [Secret] {
        let file = contents
        let all = file.allSecrets.filter { $0.project == project && (environment == nil || $0.environment == environment) }
        return all.map { item in
            Secret(id: item.id, project: item.project, environment: item.environment, name: item.name, savedOn: item.savedOn, savedAt: item.savedAt,
                   ready: item.seals[file.mac] != nil, twoVersions: all.contains { $0.id != item.id && $0.isSame(as: item) }, exposed: file.exposed.contains(item.id),
                   received: file.isReceived(item.id))
        }.sorted { ($0.environment, $0.name, $0.savedAt, $0.id) < ($1.environment, $1.name, $1.savedAt, $1.id) }
    }

    @discardableResult
    public func addProject(name: String, environments: [String] = Project.usualEnvironments) throws -> Project {
        let id = UUID().uuidString.lowercased()
        try setProject(id: id, name: name, environments: environments, isNew: true)
        return project(id: id)!
    }

    public func editProject(id: String, name: String, environments: [String]) throws { try setProject(id: id, name: name, environments: environments, isNew: false) }

    private func setProject(id: String, name: String, environments: [String], isNew: Bool) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Project.isName(name) else { throw PassRatError.badProjectName }
        guard !environments.isEmpty, environments.count <= 50, Set(environments).count == environments.count, environments.allSatisfy(Project.isEnvironment) else { throw PassRatError.badEnvironment }
        try refuseReceived(id)
        try change { next in
            guard !next.projects.contains(where: { $0.id != id && $0.name.lowercased() == name.lowercased() }) else { throw PassRatError.projectExists }
            guard isNew || next.projects.contains(where: { $0.id == id }) else { throw PassRatError.notFound }
            // Never earlier than the change it replaces, even when a clock is wrong.
            let before = next.projects.first { $0.id == id }?.changedAt ?? .distantPast
            next.projects.removeAll { $0.id == id }
            next.projects.append(Project(id: id, name: name, environments: environments, changedAt: max(Date(), before.addingTimeInterval(0.001)), changedOn: next.mac))
            next.retireWanted { $0.project == id && !environments.contains($0.environment) }
        }
    }

    /// Deletes the project and everything in it, on every Mac.
    public func deleteProject(id: String) throws {
        try refuseReceived(id)
        try change { next in
            retire(&next, \.secrets) { $0.project == id }
            retire(&next, \.files) { $0.project == id }
            if next.projects.contains(where: { $0.id == id }) { next.retired.insert(id) }
            next.dropRetired()
        }
    }

    public struct NewSecret: Equatable {
        public let name, value: String
        public init(name: String, value: String) { self.name = name; self.value = value }
    }

    /// Saves all of them or none. A secret with the same name in the same environment is replaced.
    public func saveSecrets(_ items: [NewSecret], project: String, environment: String) throws {
        guard Project.isEnvironment(environment) else { throw PassRatError.badEnvironment }
        guard items.allSatisfy({ Secret.isName($0.name) }) else { throw PassRatError.badSecretName }
        guard items.allSatisfy({ !$0.value.isEmpty }) else { throw PassRatError.emptySecret }
        try refuseReceived(project)
        try change { next in
            try next.include(environment, in: project)
            try add(items.map { (SealedSecret(id: UUID().uuidString.lowercased(), project: project, environment: environment, name: $0.name, savedOn: name, savedAt: Date(), seals: [:]), $0.value) },
                    to: &next, \.secrets)
            next.retireWanted { item in items.contains { item.isFor(project, environment, $0.name) } }
        }
    }

    public func deleteSecret(id: String) throws {
        try refuseReceived(id)
        try change { next in retire(&next, \.secrets) { $0.id == id } }
    }

    /// Opens values, by name. With the real key this shows the system approval prompt.
    /// No reply to an agent is built from the result, except a command's output after the values were taken out.
    public func openSecrets(ids: [String], context: LAContext) throws -> [String: String] {
        let file = contents
        var out: [String: String] = [:]
        for id in ids {
            guard let item = file.allSecrets.first(where: { $0.id == id }) else { throw PassRatError.secretNotFound }
            out[item.name] = try open(item, file.mac, context)
        }
        return out
    }

    public func open(_ secret: Secret, context: LAContext) throws -> String {
        guard let value = try openSecrets(ids: [secret.id], context: context)[secret.name] else { throw PassRatError.secretNotFound }
        return value
    }

    /// Two Macs saved different values. Keeps this one, as a new one, like `keep` does for logins.
    public func keepSecret(id: String, context: LAContext) throws {
        guard let item = contents.allSecrets.first(where: { $0.id == id }) else { throw PassRatError.secretNotFound }
        if let theirs = contents.received?.secrets.first(where: { $0.isSame(as: item) }) { try refuseReceived(theirs.id) }
        let value = try open(item, contents.mac, context)
        try saveSecrets([NewSecret(name: item.name, value: value)], project: item.project, environment: item.environment)
    }
}
