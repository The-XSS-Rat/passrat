import CryptoKit
import Foundation
import LocalAuthentication

// Changes made on a device that joined with a serial key, when the owner allows that for this one device.
// The device seals a new item to the owner's Macs and to itself, keeps it as a change, and leaves its changes in one file for the Macs.
// A Mac checks each one against what the device really got, does it, and answers in the device's next file. Doing a change twice does nothing.
// The Mac can't look into a new seal without asking its owner, so it keeps a copy of the vault before a device replaces or deletes something.

/// Something new, something deleted, or both, which is an edit.
struct Change: Codable, Equatable {
    let id: String
    var login: SealedLogin?
    var secret: SealedSecret?
    /// Ids of what this deletes or takes the place of. If a Mac changed the same thing meanwhile, that one has another id and stays too.
    var replaces: [String] = []
    /// The permission it was made under, see `Person.edits`.
    var grant: String?
    /// What the change is about, for the person. Only on the device itself.
    var title: String?
    /// Why the Mac didn't take it. Only on the device itself.
    var refusal: Refusal?
}

/// Why a Mac didn't do a change. A word this version doesn't know counts as `.scope`.
public enum Refusal: String, Codable, Equatable {
    case scope, off, name, damaged
    public init(from decoder: Decoder) throws { self = Refusal(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .scope }
    public var words: String {
        switch self {
        case .scope: return "Your Mac doesn't share this with this device, so it wasn't changed there."
        case .off: return "Changes from this device were turned off on your Mac after you made this one. Make it again."
        case .name: return "Your Mac doesn't take a secret with this name from another device, because it changes how programs run."
        case .damaged: return "Your Mac couldn't use this change. Make it again."
        }
    }
}

/// What the owner lets a device change, in that device's file. When it is missing, the device can't change anything.
public struct Edits: Codable, Equatable {
    /// The permission. Turning it off and on makes a new one, so what was waiting under the old one isn't done any more.
    let grant: String
    /// Whether all logins are shared, so that new ones can be added. Otherwise a login keeps its site and username.
    public var logins: Bool
    /// Ids of the projects that are shared whole, where new secrets can be added. In others a secret keeps its name.
    public let projects: [String]
    /// What became of the changes in the device's last file. Without a refusal it was done.
    var answers: [Answer] = []
    struct Answer: Codable, Equatable { let id: String; var refusal: Refusal? }
}

/// The device's file, `<device>.passrat-changes`: the same changes once for each Mac, encrypted with the key only those two have.
struct ChangeFile: Codable {
    let boxes: [String: Data]
    /// `at` only goes up on a device, so a Mac can refuse an older file that is put back.
    struct Content: Codable { var format = 1; let at: Date; let changes: [Change] }
    static let ending = "passrat-changes"
    /// How many a Mac takes from one file, how large the file may be, and how large one seal. The Worker has the same size limit.
    static let most = 200, size = 256 * 1024, sealSize = 64 * 1024
    /// Not the context of the sync files, which use the same key.
    static func context(from device: String, to mac: String) -> Data { Data("passrat-changes-v1:\(device)>\(mac)".utf8) }
}

/// A change that isn't on a Mac yet, for a window.
public struct WaitingChange: Equatable, Identifiable {
    public let id, title: String
    public let deletes: Bool
    public let refusal: Refusal?
}

extension Vault.File {
    private var open: [Change] { (changes ?? []).filter { $0.refusal == nil } }

    /// What was received, as it will be once the Mac took the changes.
    private func after<T: Sealed>(_ items: [T], _ new: (Change) -> T?) -> [T] {
        open.reduce(items) { items, change in items.filter { !change.replaces.contains($0.id) } + (new(change).map { new in items.contains { $0.id == new.id } ? [] : [new] } ?? []) }
    }
    var receivedLogins: [SealedLogin] { after(received?.logins ?? [], \.login) }
    var receivedSecrets: [SealedSecret] { after(received?.secrets ?? [], \.secret) }
}

// MARK: On the device

extension Vault {
    /// Nil when this device can't change what it got.
    public var edits: Edits? { contents.received?.edits }

    public var waitingChanges: [WaitingChange] {
        (contents.changes ?? []).map { WaitingChange(id: $0.id, title: $0.title ?? "", deletes: $0.login == nil && $0.secret == nil, refusal: $0.refusal) }
    }
    /// Whether the Mac still has to take this login or secret.
    public func isWaiting(id: String) -> Bool { (contents.changes ?? []).contains { $0.refusal == nil && ($0.login?.id ?? $0.secret?.id) == id } }

    /// Saves a new login on the owner's Macs, or changes the one with that id. The owner's Mac takes it when it is on.
    public func sendLogin(site: String, username: String, password: String, replacing old: String? = nil) throws {
        let new = try checked(NewLogin(site: site, username: username, password: password))
        try send(title: "\(new.site.hasPrefix("name:") ? String(new.site.dropFirst(5)) : new.site) \(new.username)") { file, owners in
            let before = old.flatMap { old in file.receivedLogins.first { $0.id == old } }
            if old != nil, before == nil { throw PassRatError.notFound }
            // All versions of the one that is edited. Another login is never replaced by accident.
            guard file.received?.edits?.logins == true || before?.isSame(as: new) == true else { throw PassRatError.fromElsewhere }
            let replaced = file.receivedLogins.filter { login in before.map(login.isSame) ?? false }
            guard !file.receivedLogins.contains(where: { login in login.isSame(as: new) && !replaced.contains(login) }) else { throw PassRatError.loginExists }
            return Change(id: "", login: try self.sealed(new, password, file, for: owners), replaces: replaced.map(\.id))
        }
    }

    /// The same for a secret. A new one needs a project that is shared whole.
    public func sendSecret(name: String, value: String, project: String, environment: String, replacing old: String? = nil) throws {
        guard Project.isEnvironment(environment) else { throw PassRatError.badEnvironment }
        guard Secret.isName(name) else { throw PassRatError.badSecretName }
        guard !value.isEmpty else { throw PassRatError.emptySecret }
        let new = SealedSecret(id: UUID().uuidString.lowercased(), project: project, environment: environment, name: name, savedOn: self.name, savedAt: Date(), seals: [:])
        try send(title: "\(environment): \(name)") { file, owners in
            let before = old.flatMap { old in file.receivedSecrets.first { $0.id == old } }
            if old != nil, before == nil { throw PassRatError.secretNotFound }
            guard file.received?.edits?.projects.contains(project) == true || before?.isSame(as: new) == true else { throw PassRatError.fromElsewhere }
            let replaced = file.receivedSecrets.filter { secret in before.map(secret.isSame) ?? false }
            guard !file.receivedSecrets.contains(where: { secret in secret.isSame(as: new) && !replaced.contains(secret) }) else { throw PassRatError.secretExists }
            return Change(id: "", secret: try self.sealed(new, value, file, for: owners), replaces: replaced.map(\.id))
        }
    }

    /// Deletes a received login or secret on the owner's Macs too, and so for everyone it is shared with.
    public func sendDelete(id: String) throws {
        guard let title = contents.receivedLogins.first(where: { $0.id == id }).map({ "\($0.site.hasPrefix("name:") ? String($0.site.dropFirst(5)) : $0.site) \($0.username)" })
                ?? contents.receivedSecrets.first(where: { $0.id == id }).map({ "\($0.environment): \($0.name)" }) else { throw PassRatError.notFound }
        try send(title: title) { _, _ in Change(id: "", replaces: [id]) }
    }

    /// Seals waiting changes for Macs that were added since. It opens them with the person's approval.
    public func resealChanges(context: LAContext) throws {
        let file = contents, owners = file.received?.owners ?? []
        func lacking<T: Sealed>(_ item: T?) -> [Owner] { item.map { item in owners.filter { item.seals[$0.id] == nil } } ?? [] }
        func more<T: Sealed>(_ item: T?) throws -> T? {
            guard var item, !lacking(item).isEmpty else { return item }
            let value = try open(item, file.mac, context)
            for owner in lacking(item) { item.seals[owner.id] = try Self.seal(value, item, P256.KeyAgreement.PublicKey(x963Representation: owner.publicKey)) }
            return item
        }
        var new: [String: Change] = [:]
        for var change in file.changes ?? [] where change.refusal == nil && !(lacking(change.login) + lacking(change.secret)).isEmpty {
            change.login = try more(change.login); change.secret = try more(change.secret)
            new[change.id] = change
        }
        if !new.isEmpty { try self.change { next in next.changes = next.changes?.map { new[$0.id] ?? $0 } } }
    }

    /// Forgets one that the Mac refused, or takes back one that is waiting.
    public func forgetChange(id: String) throws { try change { next in next.changes = next.changes?.filter { $0.id != id } } }

    private func send(title: String, _ make: (File, [Owner]) throws -> Change) throws {
        try change { next in
            guard let edits = next.received?.edits, let owners = next.received?.owners, !owners.isEmpty else { throw PassRatError.fromElsewhere }
            guard (next.changes ?? []).count < ChangeFile.most else { throw PassRatError.tooManyChanges }
            let made = try make(next, owners)
            next.changes = (next.changes ?? []) + [Change(id: UUID().uuidString.lowercased(), login: made.login, secret: made.secret, replaces: made.replaces, grant: edits.grant, title: title)]
            // Once for each Mac, in base64, with some room to spare.
            guard try JSONEncoder().encode(next.changes).count * owners.count * 3 / 2 < ChangeFile.size else { throw PassRatError.tooManyChanges }
        }
    }

    private func sealed<T: Sealed>(_ item: T, _ value: String, _ file: File, for owners: [Owner]) throws -> T {
        var item = item
        for (id, key) in try readers(file, item) + owners.map({ ($0.id, try P256.KeyAgreement.PublicKey(x963Representation: $0.publicKey)) }) { item.seals[id] = try Self.seal(value, item, key) }
        return item
    }

    /// The changes as the Macs should get them. They know this vault under the id this device joined with.
    func changesToSend(as device: String) -> [Change] {
        let file = contents
        func theirs<T: Sealed>(_ item: T?) -> T? {
            guard var item else { return nil }
            item.seals[device] = item.seals.removeValue(forKey: file.mac)
            return item
        }
        return (file.changes ?? []).filter { $0.refusal == nil }.map { Change(id: $0.id, login: theirs($0.login), secret: theirs($0.secret), replaces: $0.replaces, grant: $0.grant) }
    }
}

extension Vault.File {
    /// Drops what the Mac did and marks what it refused.
    mutating func settle(_ answers: [Edits.Answer]) {
        guard let before = changes, !answers.isEmpty else { return }
        var refused: Set<String> = [], left: [Change] = []
        for var change in before {
            let new = change.login?.id ?? change.secret?.id
            if change.refusal == nil, let answer = answers.first(where: { $0.id == change.id }) {
                guard let refusal = answer.refusal else { continue }
                change.refusal = refusal
                if let new { refused.insert(new) }
            } else if new == nil, !change.replaces.isEmpty, refused.isSuperset(of: change.replaces) { continue } // it never got there, so there is nothing to delete
            left.append(change)
        }
        changes = left.isEmpty ? nil : left
    }
}

// MARK: On the owner's Mac

extension Vault {
    /// Does what a device asked for, as far as the owner lets it. `given` is what the device gets from this Mac now, and with it what it may change.
    /// A change without an answer couldn't be done yet: a Mac is missing among its readers, or it is about something only another Mac has.
    /// This never changes what is shared or with whom.
    func take(_ changes: [Change], from device: String, given: Shared) throws -> [Edits.Answer] {
        var answers: [Edits.Answer] = []
        try change { next in
            answers = []
            guard let person = next.people.first(where: { $0.id == device }), let grant = person.edits, let edits = given.edits else { return }
            var mine = Set(given.logins.map(\.id) + (given.secrets ?? []).map(\.id))
            let before = next
            for change in changes.prefix(ChangeFile.most) where UUID(uuidString: change.id) != nil {
                if let answer = change.grant == grant ? Self.take(change, person, edits, &mine, &next) : Edits.Answer(id: change.id, refusal: .off) { answers.append(answer) }
            }
            next.dropRetired()
            // The new passwords can't be checked here, and a retired one never comes back by itself.
            if next.retired != before.retired { try saveCopy(before, "vault-before-phone") }
        }
        return answers
    }

    private static func take(_ change: Change, _ person: Person, _ edits: Edits, _ mine: inout Set<String>, _ next: inout File) -> Edits.Answer? {
        let done = Edits.Answer(id: change.id), new = change.login?.id ?? change.secret?.id
        func no(_ why: Refusal) -> Edits.Answer { Edits.Answer(id: change.id, refusal: why) }
        guard change.login == nil || change.secret == nil, new != nil || !change.replaces.isEmpty else { return no(.damaged) }
        // Done before, here or on another Mac. What it made may even be replaced already, and never comes back.
        if let new, next.retired.contains(new) || next.logins.contains(where: { $0.id == new }) || next.secrets.contains(where: { $0.id == new }) { return done }
        // The device picks the id. With the one of a Mac, a device, a project, a file or a passkey, deleting the new item again would retire that too.
        if let new, next.mac == new || next.macs.contains(where: { $0.id == new }) || next.people.contains(where: { $0.id == new }) || next.projects.contains(where: { $0.id == new })
            || next.allFiles.contains(where: { $0.id == new }) || next.allPasskeys.contains(where: { $0.id == new }) || next.allCodes.contains(where: { $0.id == new }) { return no(.damaged) }

        // Only what is named, never something else with the same site or name. That way two Macs do exactly the same.
        let logins = next.logins.filter { change.replaces.contains($0.id) }, secrets = next.secrets.filter { change.replaces.contains($0.id) }
        guard mine.isSuperset(of: logins.map(\.id) + secrets.map(\.id)) else { return no(.scope) }
        if new == nil, !change.replaces.allSatisfy({ id in next.retired.contains(id) || logins.contains { $0.id == id } || secrets.contains { $0.id == id } }) { return nil }

        let owners = [next.mac] + next.macs.map(\.id)
        func isSound<T: Sealed>(_ item: T) -> Bool {
            item.isValid && UUID(uuidString: item.id) != nil && item.id == item.id.lowercased() && isSeal(item.seals[person.id])
                && owners.allSatisfy { item.seals[$0] == nil || isSeal(item.seals[$0]) }
        }
        func isSeal(_ seal: Seal?) -> Bool { seal.map { $0.ciphertext.count > 16 && $0.ciphertext.count <= ChangeFile.sealSize && (try? P256.KeyAgreement.PublicKey(x963Representation: $0.encapsulatedKey)) != nil } ?? false }
        func readers<T: Sealed>(_ item: T) -> [String: Seal] { item.seals.filter { $0.key == person.id || owners.contains($0.key) } }
        if let item = change.login {
            guard isSound(item), secrets.isEmpty else { return no(.damaged) }
            guard person.mayOpen(item), edits.logins || next.logins.contains(where: { mine.contains($0.id) && $0.isSame(as: item) }) else { return no(.scope) }
            // Nothing would seal it for a Mac that is missing later on.
            guard owners.allSatisfy({ item.seals[$0] != nil }) else { return nil }
            next.logins.append(SealedLogin(id: item.id, site: item.site, username: item.username, savedOn: person.name, savedAt: min(item.savedAt, Date()), seals: readers(item)))
        }
        if let item = change.secret {
            guard isSound(item), logins.isEmpty else { return no(.damaged) }
            guard person.mayOpen(item), next.projects.contains(where: { $0.id == item.project && $0.environments.contains(item.environment) }),
                  edits.projects.contains(item.project) || next.secrets.contains(where: { mine.contains($0.id) && $0.isSame(as: item) }) else { return no(.scope) }
            #if os(macOS)
            guard Runner.isAllowed(item.name) else { return no(.name) }
            #endif
            guard owners.allSatisfy({ item.seals[$0] != nil }) else { return nil }
            next.secrets.append(SealedSecret(id: item.id, project: item.project, environment: item.environment, name: item.name, savedOn: person.name, savedAt: min(item.savedAt, Date()), seals: readers(item)))
        }
        if let new { mine.insert(new) }
        next.retired.formUnion(logins.map(\.id) + secrets.map(\.id))
        next.logins.removeAll { login in logins.contains { $0.id == login.id } }
        next.secrets.removeAll { secret in secrets.contains { $0.id == secret.id } }
        return done
    }
}

/// What a Mac remembers about the last file of each device, in `changes.json`.
struct SeenChanges: Codable, Equatable {
    var at: Date
    /// Refused stays refused, also when more is shared later.
    var refused: [Edits.Answer] = []
}
