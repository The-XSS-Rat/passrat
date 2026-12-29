import Foundation

/// A name without a value yet, such as a secret GitHub has and PassRat doesn't. It is kept apart from the secrets, so nothing
/// can use an empty one or send it somewhere, and devices with a serial key don't get it. It goes when the secret is saved.
public struct Wanted: Codable, Equatable, Identifiable {
    public let id: String
    public let project, environment, name: String
    /// Where the name was found, to show.
    public let source: String
    let at: Date

    var isValid: Bool { Secret.isName(name) && Project.isEnvironment(environment) && Vault.isShowable(source) && Vault.isShowable(project) }
    /// GitHub doesn't tell upper and lower case apart.
    func isFor(_ project: String, _ environment: String, _ name: String) -> Bool {
        self.project == project && self.environment == environment && self.name.lowercased() == name.lowercased()
    }
}

extension Vault.File {
    var allWanted: [Wanted] { get { wanted ?? [] } set { wanted = newValue.isEmpty ? nil : newValue } }

    mutating func retireWanted(where matches: (Wanted) -> Bool) {
        retired.formUnion(allWanted.filter(matches).map(\.id))
        allWanted.removeAll(where: matches)
    }
}

extension Vault {
    /// Names that still need a value, in one project or in all.
    public func wanted(project: String? = nil) -> [Wanted] {
        let file = contents
        var seen: Set<[String]> = []
        let filled = Set(file.allSecrets.map { [$0.project, $0.environment, $0.name.lowercased()] })
        // Two Macs can have added the same name.
        return file.allWanted.sorted { $0.id < $1.id }.filter { item in
            let key = [item.project, item.environment, item.name.lowercased()]
            return (project == nil || item.project == project) && file.projects.contains { $0.id == item.project } && !filled.contains(key) && seen.insert(key).inserted
        }.sorted { ($0.project, $0.environment, $0.name) < ($1.project, $1.environment, $1.name) }
    }

    /// Adds names without a value. What is already there, with or without one, stays as it is. Returns how many are new.
    @discardableResult
    public func addWanted(_ names: [String], project: String, environment: String, source: String) throws -> Int {
        guard Project.isEnvironment(environment) else { throw PassRatError.badEnvironment }
        guard names.allSatisfy(Secret.isName), Self.isShowable(source) else { throw PassRatError.badSecretName }
        try refuseReceived(project)
        var added = 0
        try change { next in
            added = 0
            try next.include(environment, in: project)
            for name in names {
                guard !next.allSecrets.contains(where: { $0.project == project && $0.environment == environment && $0.name.lowercased() == name.lowercased() }),
                      !next.allWanted.contains(where: { $0.isFor(project, environment, name) }) else { continue }
                next.allWanted.append(Wanted(id: UUID().uuidString.lowercased(), project: project, environment: environment, name: name, source: source, at: Date()))
                added += 1
            }
        }
        return added
    }

    public func removeWanted(_ item: Wanted) throws { try change { next in next.retireWanted { $0.isFor(item.project, item.environment, item.name) } } }
}
