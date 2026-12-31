import CryptoKit
import Foundation
import LocalAuthentication

/// Someone else's device, such as an employee's PC. It gets what was shared with it,
/// can't change anything unless the owner allows it for this device, and is never in `macs`, which opens everything.
public struct Person: Codable, Equatable, Identifiable {
    /// The id of the device.
    public let id: String
    public internal(set) var name: String
    let publicKey: Data
    let syncKey: Data
    /// Whole projects by id, single secrets as `project/environment/name`, files as `project//id`, logins as `login/site/username`,
    /// all logins, also later ones, as `logins`, and all sign-in codes as `codes`. `no-mailbox` keeps the sign-up inbox from it.
    public internal(set) var shared: Set<String>
    var changedAt: Date
    var changedOn: String
    /// Set while the device may add, change and delete what is shared with it. A new id each time the owner turns it on.
    var edits: String?
    public var mayEdit: Bool { edits != nil }

    var device: Mac { Mac(id: id, name: name, publicKey: publicKey, syncKey: syncKey) }
    var isValid: Bool {
        Project.isName(name) && UUID(uuidString: id) != nil && [publicKey, syncKey].allSatisfy { (try? P256.KeyAgreement.PublicKey(x963Representation: $0)) != nil }
    }
    /// The Worker can encrypt for it.
    var canReadMail: Bool { UUID(uuidString: id) != nil && (try? P256.KeyAgreement.PublicKey(x963Representation: syncKey)) != nil }
    func mayOpen<T: Sealed>(_ item: T) -> Bool { !shared.isDisjoint(with: item.scopes) }
    func isNewer(than other: Person) -> Bool { (changedAt, changedOn) > (other.changedAt, other.changedOn) }
}

/// One of the owner's Macs, in what a person gets. The person's device takes files from these only.
struct Owner: Codable, Equatable { let id: String; let publicKey: Data; let syncKey: Data? }

extension Vault {
    public var people: [Person] { contents.people.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) } }

    /// The devices that read the sign-up inbox: all of them, except those the owner took out. The Worker takes 50.
    public var mailReaders: [Mailbox.Reader] { Array(allMailReaders.prefix(Mailbox.mostReaders)) }
    /// How many more should read it than can.
    public var mailReadersLeftOut: Int { max(0, allMailReaders.count - Mailbox.mostReaders) }
    /// Whether this device is among those that can when it should read the inbox. Without one it is about a device that is still to come,
    /// which can also take the place of another.
    public func hasMailPlace(_ person: Person? = nil) -> Bool {
        let id = person?.id.lowercased()
        return allMailReaders.filter { $0.id != id && (id == nil || $0.id < id!) }.count < Mailbox.mostReaders
    }
    private var allMailReaders: [Mailbox.Reader] {
        // The Worker knows ids in lower case only, and skips what it can't use. In a fixed order, so the same devices make the same list.
        contents.people.filter { !$0.shared.contains(Sharing.noMailbox) && $0.canReadMail }.map { Mailbox.Reader(id: $0.id.lowercased(), key: $0.syncKey) }.sorted { $0.id < $1.id }
    }

    /// How many shared items this person should be able to open but can't yet, because another Mac saved them
    /// before it knew about this person.
    public func waiting(for person: Person) -> Int { lacking(contents.secrets, person) + lacking(contents.logins, person) + lacking(contents.files, person) + lacking(contents.allCodes, person) }
    private func lacking<T: Sealed>(_ items: [T], _ person: Person) -> Int { items.filter { person.mayOpen($0) && $0.seals[person.id] == nil }.count }

    func setPerson(id: String, name: String, publicKey: Data, syncKey: Data, shared: Set<String>, edits: Bool, context: LAContext) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Project.isName(name) else { throw PassRatError.badPersonName }
        guard !contents.retired.contains(id) else { throw PassRatError.wasRemoved }
        let theirs = try P256.KeyAgreement.PublicKey(x963Representation: publicKey)
        var values: [String: String] = [:]
        func todo<T: Sealed>(_ items: [T], _ mac: String) -> [T] {
            items.filter { !shared.isDisjoint(with: $0.scopes) && $0.seals[id] == nil && $0.seals[mac] != nil }
        }
        func give<T: Sealed>(_ items: inout [T]) throws {
            for index in items.indices where !shared.isDisjoint(with: items[index].scopes) && items[index].seals[id] == nil {
                if let value = values[items[index].id] { items[index].seals[id] = try Self.seal(value, items[index], theirs) }
            }
        }
        while true {
            let start = contents
            for item in todo(start.secrets, start.mac) where values[item.id] == nil { values[item.id] = try open(item, start.mac, context) }
            for item in todo(start.logins, start.mac) where values[item.id] == nil { values[item.id] = try open(item, start.mac, context) }
            for item in todo(start.files, start.mac) where values[item.id] == nil { values[item.id] = try open(item, start.mac, context) }
            for item in todo(start.allCodes, start.mac) where values[item.id] == nil { values[item.id] = try open(item, start.mac, context) }
            var missed = false
            try change { next in
                // Something was saved while the owner was approving: once more.
                missed = (todo(next.secrets, next.mac).map(\.id) + todo(next.logins, next.mac).map(\.id) + todo(next.files, next.mac).map(\.id) + todo(next.allCodes, next.mac).map(\.id)).contains { values[$0] == nil }
                if missed { return }
                guard !next.retired.contains(id) else { throw PassRatError.wasRemoved }
                let old = next.people.first { $0.id == id }, before = old?.changedAt ?? .distantPast
                next.people.removeAll { $0.id == id }
                next.people.append(Person(id: id, name: name, publicKey: publicKey, syncKey: syncKey, shared: shared,
                                          changedAt: max(Date(), before.addingTimeInterval(0.001)), changedOn: next.mac, edits: edits ? old?.edits ?? UUID().uuidString.lowercased() : nil))
                next.dropRetired()
                try give(&next.secrets)
                try give(&next.logins)
                try give(&next.files)
                try give(&next.allCodes)
            }
            if !missed { return }
        }
    }

    /// The device's id is remembered for good, so its access can't come back from a Mac that hasn't heard yet.
    func removePerson(id: String) throws {
        try change { next in
            if next.people.contains(where: { $0.id == id }) { next.retired.insert(id) }
            next.dropRetired()
        }
    }

    /// Stops sharing with one of the owner's own Macs, on every other Mac too. The id is remembered for good.
    func removeMac(id: String) throws {
        try change { next in
            if next.macs.contains(where: { $0.id == id }) { next.retired.insert(id) }
            next.dropRetired()
        }
    }

    /// What one person gets: only what is shared with them. The newest file replaces the one before it, so
    /// there is nothing about deleted items, and nothing about other people or devices.
    func content(for person: Person, from all: Shared, me: Mac) -> Shared {
        func only<T: Sealed>(_ items: [T]) -> [T] {
            items.filter { person.mayOpen($0) && $0.seals[person.id] != nil }.map { item in
                var item = item
                item.seals = item.seals.filter { $0.key == person.id }
                return item
            }
        }
        let secrets = only(all.secrets ?? []), files = only(all.files ?? []), codes = only(all.codes ?? [])
        let projects = (all.projects ?? []).compactMap { project -> Project? in
            if person.shared.contains(project.id) { return project }
            // With single secrets, only the environments those are in.
            var project = project
            project.environments = Set(secrets.filter { $0.project == project.id }.map(\.environment)).sorted()
            return project.environments.isEmpty && !files.contains { $0.project == project.id } ? nil : project
        }
        return Shared(logins: only(all.logins), retired: [], projects: projects, secrets: secrets, files: files, kind: "member", format: 1,
                      owners: ([me] + contents.macs).map { Owner(id: $0.id, publicKey: $0.publicKey, syncKey: $0.syncKey) },
                      edits: person.edits.map { Edits(grant: $0, logins: person.shared.contains(Sharing.logins), projects: projects.map(\.id).filter(person.shared.contains).sorted()) }, home: all.home, codes: codes.isEmpty ? nil : codes)
    }
}
