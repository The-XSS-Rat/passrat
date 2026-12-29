import Foundation

/// Which project and environment belongs with a place on GitHub, and what was sent there. No values, and only on this Mac.
public struct GitHubLink: Codable, Equatable {
    /// Which version of a secret GitHub got, and the date GitHub gave it, to see whether either side changed.
    struct Sent: Codable, Equatable { let id, updated: String }
    public let place: GitHubPlace
    public let project, environment: String
    var sent: [String: Sent] = [:]
}

public final class GitHubBook {
    private struct File: Codable, Equatable { var links: [GitHubLink] = []; var daily = true; var checked: Date?; var told: Set<String> = [] }
    private let url: URL
    private let lock = NSLock()
    private var file: File

    public init(directory: URL) {
        url = directory.appendingPathComponent("github.json")
        file = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(File.self, from: $0) } ?? File()
    }

    public var links: [GitHubLink] { lock.withLock { file.links } }
    /// Look once a day, after the first time the person did it.
    public var daily: Bool { get { lock.withLock { file.daily } } set { change { $0.daily = newValue } } }
    public var checked: Date? { lock.withLock { file.checked } }
    public func isDue(_ now: Date = Date()) -> Bool { lock.withLock { file.daily && file.checked.map { now.timeIntervalSince($0) >= 86400 || $0 > now } == true } }

    public func link(_ place: GitHubPlace, project: String, environment: String) {
        change { file in
            // The last one used comes first.
            let old = file.links.first { $0.place == place && $0.project == project && $0.environment == environment }
            file.links.removeAll { $0.place == place && $0.project == project && $0.environment == environment }
            file.links.insert(old ?? GitHubLink(place: place, project: project, environment: environment), at: 0)
        }
    }
    func sent(_ items: [String: GitHubLink.Sent], to place: GitHubPlace, project: String, environment: String) {
        link(place, project: project, environment: environment)
        change { $0.links[0].sent.merge(items) { $1 } }
    }

    /// Remembers which missing names the person knows about, and returns the ones that are new.
    public func checked(_ missing: Set<String>, at now: Date = Date()) -> Set<String> {
        let new = lock.withLock { missing.subtracting(file.told) }
        change { $0.checked = now; $0.told = missing }
        return new
    }
    public func forget() { change { $0 = File() } }

    private func change(_ work: (inout File) -> Void) {
        lock.withLock {
            var next = file
            work(&next)
            guard next != file else { return }
            file = next
            if let data = try? JSONEncoder().encode(next) { try? Vault.writePrivate(data, to: url) }
        }
    }
}

/// One secret on its way to GitHub, and what is there now.
public struct GitHubRow: Equatable, Identifiable {
    public enum State: Equatable { case new, changed, same, other, badName, notReady }
    public let secret: Secret
    public let state: State
    public var id: String { secret.id }
    public var canSend: Bool { state != .badName && state != .notReady }
    /// What GitHub has from somewhere else is only replaced when the person ticks it, because it can't be read back.
    public var isPicked: Bool { state == .new || state == .changed }
}

extension GitHubBook {
    public static func rows(_ secrets: [Secret], on github: [GitHubSecret], link: GitHubLink?) -> [GitHubRow] {
        // GitHub doesn't tell upper and lower case apart, so two such names here can't both go there.
        let names = Dictionary(grouping: secrets, by: { $0.name.uppercased() })
        return secrets.map { secret in
            let name = secret.name.uppercased(), there = github.first { $0.name.uppercased() == name }, sent = link?.sent[name]
            let state: GitHubRow.State
            if !GitHubSecret.isName(secret.name) || Set(names[name]!.map(\.name)).count > 1 { state = .badName } else if !secret.ready || secret.twoVersions { state = .notReady }
            else if there == nil { state = .new } else if sent == nil || sent!.updated != there!.updated { state = .other } else { state = sent!.id == secret.id ? .same : .changed }
            return GitHubRow(secret: secret, state: state)
        }
    }

    /// Sends the values, one by one, after the person approved. The ones that arrived are remembered, also when a later one fails.
    /// Returns how many arrived, and what went wrong.
    public func push(_ secrets: [Secret], values: [String: String], to place: GitHubPlace, project: String, environment: String, with github: GitHub) throws -> (sent: Int, failed: [String: String]) {
        let key = try github.publicKey(of: place)
        var arrived: [Secret] = [], failed: [String: String] = [:], stop: String?
        for secret in secrets {
            if let stop { failed[secret.name] = stop; continue }
            do {
                guard let value = values[secret.name], !value.isEmpty else { throw PassRatError.emptySecret }
                try github.put(secret.name, value, in: place, key: key)
                arrived.append(secret)
            } catch {
                failed[secret.name] = error.localizedDescription
                if (error as? GitHubProblem)?.isFinal == true { stop = error.localizedDescription }
            }
        }
        if !arrived.isEmpty {
            // Without these dates they count as changed on GitHub, so PassRat asks again instead of guessing.
            let there = (try? github.secrets(in: place)) ?? []
            var items: [String: GitHubLink.Sent] = [:]
            for secret in arrived { items[secret.name.uppercased()] = there.first { $0.name.uppercased() == secret.name.uppercased() }.map { .init(id: secret.id, updated: $0.updated) } }
            sent(items, to: place, project: project, environment: environment)
        }
        return (arrived.count, failed)
    }
}

/// What a name on GitHub means for the vault.
public struct GitHubMatch: Equatable, Identifiable {
    public enum State: Equatable { case filled, empty, elsewhere(String), missing }
    public let name: String
    public let state: State
    public var id: String { name }
}

extension Vault {
    /// Where the names of this place would go, unless the person chooses something else. `project` is nil for a new one.
    public func target(for place: GitHubPlace, links: [GitHubLink]) -> (project: String?, name: String, environment: String) {
        let mine = projects.filter { !$0.received }
        if let link = links.first(where: { $0.place == place }), let project = mine.first(where: { $0.id == link.project }), project.environments.contains(link.environment) {
            return (project.id, project.name, link.environment)
        }
        let short = GitHubRepo(name: place.repo, isPrivate: true).short
        let project = mine.first { $0.name.lowercased() == short.lowercased() } ?? links.first { $0.place.repo == place.repo }.flatMap { link in mine.first { $0.id == link.project } }
        let there = project?.environments ?? Project.usualEnvironments
        let environment: String
        if let name = place.environment {
            let usual = ["production": "prod", "development": "dev", "stage": "staging"][name.lowercased()]
            let plain = String(name.map { Project.isEnvironment(String($0)) ? $0 : "-" }.prefix(40))
            environment = there.first { $0.lowercased() == name.lowercased() } ?? there.first { $0 == usual } ?? plain
        } else { environment = there.contains("prod") ? "prod" : there.first ?? "prod" }
        return (project?.id, project?.name ?? String(short.prefix(60)), environment)
    }

    /// Compares names only. A name that is in another project may well be another value, so that is only pointed out.
    public func matches(_ names: [String], project: String?, environment: String) -> [GitHubMatch] {
        let titles = Dictionary(projects.map { ($0.id, $0.name) }) { first, _ in first }, all = titles.keys.flatMap { secrets(project: $0) }, empty = wanted()
        return names.map { name in
            let same = all.filter { $0.name.lowercased() == name.lowercased() }
            if same.contains(where: { $0.project == project && $0.environment == environment }) { return GitHubMatch(name: name, state: .filled) }
            if let project, empty.contains(where: { $0.isFor(project, environment, name) }) { return GitHubMatch(name: name, state: .empty) }
            let places = Set(same.map { "\(titles[$0.project] ?? ""), \($0.environment)" }).sorted()
            if let first = places.first { return GitHubMatch(name: name, state: .elsewhere(first + (places.count > 1 ? " and \(places.count - 1) more" : ""))) }
            return GitHubMatch(name: name, state: .missing)
        }
    }
}
