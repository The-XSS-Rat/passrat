import CryptoKit
import Foundation
import LocalAuthentication

/// What Claude may see about a login. There is no password in this type.
public struct Login: Codable, Equatable, Identifiable {
    public let id: String
    public let site: String
    public let username: String
    /// False until another Mac has approved this one.
    public var ready = true
    /// Shared with this device by another one. It can be used here, but only changed there.
    public var received = false
    /// The site, or the name of a login that has no website.
    public var title: String { hasSite ? site : String(site.dropFirst(5)) }
    public var hasSite: Bool { !site.hasPrefix("name:") }
    /// Set when two Macs saved different passwords for this login: where and when this one was saved.
    public var version: String?
}

/// Another Mac that shares this vault, with the public halves of two keys in its own security chip:
/// one for passwords, which asks its owner each time, and one for the sync files, which doesn't.
public struct Mac: Codable, Equatable, Identifiable {
    public let id: String
    public let name: String
    let publicKey: Data
    let syncKey: Data?
    /// The name is only for showing. A Mac with other keys is another Mac.
    public static func == (a: Mac, b: Mac) -> Bool { a.id == b.id && a.publicKey == b.publicKey && a.syncKey == b.syncKey }
}

struct Seal: Codable, Equatable { let encapsulatedKey: Data; let ciphertext: Data }

/// Something secret in the vault, sealed once for each Mac that may open it.
protocol Sealed: Codable, Equatable {
    var id: String { get }
    var savedOn: String { get }
    var savedAt: Date { get }
    var seals: [String: Seal] { get set }
    /// Everything but the secret itself.
    var boundParts: [String] { get }
    /// What to share to give someone this: its project, or `project/environment/name` for just this one.
    /// A login goes by site and username. Nothing is shared with someone else unless the owner picked it.
    var scopes: [String] { get }
    /// Whether something from another Mac makes sense here.
    var isValid: Bool { get }
    /// The same thing saved at another time or on another Mac.
    func isSame(as other: Self) -> Bool
}

extension Sealed {
    /// Bound into the encryption, so editing the site, name or project in the file makes
    /// the secret impossible to open.
    var binding: Data {
        var out = Data()
        for part in boundParts {
            let bytes = Data(part.utf8)
            withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(bytes)
        }
        return out
    }
}

/// One saved password. It never changes: saving again makes a new one and retires the old.
/// The password is sealed once for each Mac that may open it.
struct SealedLogin: Sealed {
    let id: String
    let site: String
    let username: String
    let savedOn: String
    let savedAt: Date
    var seals: [String: Seal]

    func isSame(as other: SealedLogin) -> Bool { site == other.site && username == other.username }

    var boundParts: [String] { [id, site, username] }
    var scopes: [String] { ["login/\(site)/\(username)", Sharing.logins] }
    var isValid: Bool { Origin.place(site) == site && Vault.isShowable(username) && Vault.isShowable(savedOn) }
}

/// Holds the private key. Sealing needs only the public key; opening asks the person.
public protocol VaultKey {
    var publicKey: P256.KeyAgreement.PublicKey { get }
    func open(encapsulatedKey: Data, ciphertext: Data, binding: Data, context: LAContext) throws -> Data
}

public enum Scheme {
    public static let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
    public static let info = Data("passrat-login-v1".utf8)
}

/// Key made inside the Mac's Secure Enclave. It cannot leave this Mac, and the chip itself
/// asks for Touch ID or the Mac password before each use.
public struct EnclaveKey: VaultKey {
    let blob: Data
    public let publicKey: P256.KeyAgreement.PublicKey

    public init(blob: Data) throws {
        self.blob = blob
        publicKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob).publicKey
    }

    static func create() throws -> Data {
        #if targetEnvironment(simulator)
        // The iPhone simulator, for tests with made-up logins, can't make a key that asks for approval.
        let flags: SecAccessControlCreateFlags = .privateKeyUsage
        #else
        let flags: SecAccessControlCreateFlags = [.privateKeyUsage, .userPresence]
        #endif
        return try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access(kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags)).dataRepresentation
    }

    /// The rules the chip keeps for a key.
    static func access(_ when: CFString, _ flags: SecAccessControlCreateFlags) throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, when, flags, &error) else { throw error!.takeRetainedValue() }
        return access
    }

    public func open(encapsulatedKey: Data, ciphertext: Data, binding: Data, context: LAContext) throws -> Data {
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob, authenticationContext: context)
        var recipient = try HPKE.Recipient(
            privateKey: key, ciphersuite: Scheme.suite, info: Scheme.info, encapsulatedKey: encapsulatedKey)
        return try recipient.open(ciphertext, authenticating: binding)
    }
}

public final class Vault {
    /// `retired` holds the ids of replaced and deleted logins and only ever grows. Merging two vaults is
    /// joining both lists and dropping what either side retired, so the order and timing don't matter,
    /// and two passwords saved at the same time on two Macs both survive.
    struct File: Codable, Equatable {
        var version = 4; var mac: String; var macs: [Mac] = []; var logins: [SealedLogin] = []; var retired: Set<String> = []
        var projects: [Project] = []; var secrets: [SealedSecret] = []; var people: [Person] = []
        var files: [SealedFile] = []
        /// Ids of what someone could open who no longer may. Replacing a value gives it a new id, which clears it here.
        var exposed: Set<String> = []
        /// What another device shared with this one, after it joined with a serial key.
        var received: Received?
        /// Left out when there are none, so the file stays as it was.
        var passkeys: [SealedPasskey]?
        /// Made on this device for the one that shared with it, and not there yet, see `Changes.swift`.
        var changes: [Change]?
        /// Left out when there is none, like the passkeys.
        var registrations: [SealedRegistration]?
        /// Names without a value, see `Wanted.swift`. Left out when there are none.
        var wanted: [Wanted]?
        /// Accounts from an authenticator app. Left out when there are none.
        var codes: [SealedCode]?
        var allCodes: [SealedCode] { get { codes ?? [] } set { codes = newValue.isEmpty ? nil : newValue } }
        var allRegistrations: [SealedRegistration] { get { registrations ?? [] } set { registrations = newValue.isEmpty ? nil : newValue } }
        var allPasskeys: [SealedPasskey] { get { passkeys ?? [] } set { passkeys = newValue.isEmpty ? nil : newValue } }

        // What this device can use. Everything that is sent on, changed or deleted works with the own lists only.
        var allLogins: [SealedLogin] { logins + receivedLogins }
        var allSecrets: [SealedSecret] { secrets + receivedSecrets }
        var allFiles: [SealedFile] { files + (received?.files ?? []) }
        /// `allCodes` are the own ones.
        var usableCodes: [SealedCode] { allCodes + (received?.codes ?? []) }

        mutating func dropRetired() {
            macs.removeAll { retired.contains($0.id) }
            people.removeAll { retired.contains($0.id) }
            logins.removeAll { retired.contains($0.id) }
            projects.removeAll { retired.contains($0.id) }
            secrets.removeAll { retired.contains($0.id) || retired.contains($0.project) }
            // Their ids too, so the content, which is kept apart, is deleted everywhere.
            retired.formUnion(files.filter { retired.contains($0.project) }.map(\.id))
            files.removeAll { retired.contains($0.id) }
            let gone = retired
            var keys = allPasskeys.filter { !gone.contains($0.id) }
            _ = Self.tidy(&keys, people, retired)
            allPasskeys = keys
            allRegistrations = allRegistrations.filter { !gone.contains($0.id) }
            var codes = allCodes.filter { !gone.contains($0.id) }
            _ = Self.tidy(&codes, people, retired)
            allCodes = codes
            allWanted = allWanted.filter { !gone.contains($0.id) && !gone.contains($0.project) }
            exposed.formUnion(Self.tidy(&logins, people, retired))
            exposed.formUnion(Self.tidy(&secrets, people, retired))
            exposed.formUnion(Self.tidy(&files, people, retired))
            exposed.formIntersection(logins.map(\.id) + secrets.map(\.id) + files.map(\.id))
        }

        /// What someone may no longer open isn't kept for them either, also when another Mac still sends it.
        private static func tidy<T: Sealed>(_ items: inout [T], _ people: [Person], _ retired: Set<String>) -> Set<String> {
            var exposed: Set<String> = []
            for index in items.indices {
                let item = items[index]
                items[index].seals = item.seals.filter { seal in !retired.contains(seal.key) && (people.first { $0.id == seal.key }?.mayOpen(item) ?? true) }
                if items[index].seals.count < item.seals.count { exposed.insert(item.id) }
            }
            return exposed
        }
    }
    private struct SecondFile: Codable { let mac: String; let macs: [Mac]; let logins: [SealedLogin]; let retired: Set<String> }

    /// An iPhone doesn't tell apps the name its owner gave it.
    public static var deviceName: String? {
        #if os(macOS)
        Host.current().localizedName
        #else
        "iPhone"
        #endif
    }

    private let fileURL: URL
    /// The encrypted content of saved files, one for each.
    let filesFolder: URL
    private let key: VaultKey
    let name: String
    private var file: File
    private let lock = NSLock()
    /// Called after every change to the file.
    public var changed: (() -> Void)?

    public init(directory: URL, key: VaultKey, name: String = Vault.deviceName ?? "This Mac") throws {
        fileURL = directory.appendingPathComponent("vault.json")
        filesFolder = directory.appendingPathComponent("files")
        self.key = key
        self.name = Self.isShowable(name) ? name : "Mac"
        let (found, version) = try Self.read(fileURL)
        file = found
        // This Mac's id has to stay the same from the start.
        if version != found.version {
            // Older versions of PassRat can't read the new file, so the old one stays next to it.
            let old = directory.appendingPathComponent(version == 3 ? "vault-before-0.7.json" : "vault-before-0.6.json")
            if FileManager.default.fileExists(atPath: fileURL.path), !FileManager.default.fileExists(atPath: old.path) {
                try Self.writePrivate(Data(contentsOf: fileURL), to: old)
            }
            try Self.writePrivate(try JSONEncoder().encode(file), to: fileURL)
        }
    }

    /// Opens the real vault, making its key the first time.
    public static func openOnThisMac(directory: URL) throws -> Vault {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let keyURL = directory.appendingPathComponent("key.bin")
        if !fm.fileExists(atPath: keyURL.path) {
            let file = try read(directory.appendingPathComponent("vault.json")).file
            guard file.allLogins.isEmpty && file.allSecrets.isEmpty && file.allFiles.isEmpty && file.allPasskeys.isEmpty && file.allRegistrations.isEmpty && file.usableCodes.isEmpty else { throw PassRatError.keyMissing }
            try writePrivate(EnclaveKey.create(), to: keyURL)
        }
        return try Vault(directory: directory, key: EnclaveKey(blob: Data(contentsOf: keyURL)))
    }

    public func list() -> [Login] {
        lock.withLock {
            let mine = Set(file.logins.map(\.id))
            return file.allLogins.map { login in
                let others = file.allLogins.filter { $0.isSame(as: login) }.count > 1
                return Login(id: login.id, site: login.site, username: login.username,
                             ready: login.seals[file.mac] != nil, received: !mine.contains(login.id),
                             version: others ? "saved on \(login.savedOn), \(login.savedAt.formatted(date: .abbreviated, time: .shortened))" : nil)
            }.sorted { ($0.site, $0.username, $0.version ?? "", $0.id) < ($1.site, $1.username, $1.version ?? "", $1.id) }
        }
    }

    public func login(id: String) -> Login? { list().first { $0.id == id } }

    /// Saves a login for this Mac and every Mac that shares the vault. The same site and username
    /// replaces the old password.
    @discardableResult
    public func save(site: String, username: String, password: String) throws -> Login {
        let id = try save([NewLogin(site: site, username: username, password: password)])[0]
        return login(id: id)!
    }

    public struct NewLogin: Equatable {
        public let site, username, password: String
        public init(site: String, username: String, password: String) { self.site = site; self.username = username; self.password = password }
    }

    /// Saves all of them or none.
    @discardableResult
    public func save(_ items: [NewLogin]) throws -> [String] {
        let new = try items.map { item -> (SealedLogin, String) in
            (try checked(item), item.password)
        }
        try change { next in try add(new, to: &next, \.logins) }
        return new.map(\.0.id)
    }

    func checked(_ item: NewLogin) throws -> SealedLogin {
        guard let origin = Origin.place(item.site) else { throw item.site.hasPrefix("name:") ? PassRatError.badLoginName : PassRatError.badSite }
        let name = item.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isShowable(name) else { throw PassRatError.badUsername }
        guard !item.password.isEmpty else { throw PassRatError.emptyPassword }
        return SealedLogin(id: UUID().uuidString.lowercased(), site: origin, username: name, savedOn: self.name, savedAt: Date(), seals: [:])
    }

    /// Seals new items for every Mac and retires what they replace.
    func add<T: Sealed>(_ new: [(T, String)], to file: inout File, _ list: WritableKeyPath<File, [T]>) throws {
        for (item, value) in new {
            var item = item
            for (mac, publicKey) in try readers(file, item) { item.seals[mac] = try Self.seal(value, item, publicKey) }
            retire(&file, list) { $0.isSame(as: item) }
            file[keyPath: list].append(item)
        }
    }

    public func delete(id: String) throws {
        try refuseReceived(id)
        try change { next in retire(&next, \.logins) { $0.id == id } }
    }

    /// Opens one password. With the real key this shows the system approval prompt.
    /// Only the filler, the backup and sharing call this; no reply to Claude is built from it.
    public func openPassword(id: String, context: LAContext) throws -> (login: Login, password: String) {
        guard let login = login(id: id), let (sealed, mac) = lock.withLock({ file.allLogins.first { $0.id == id }.map { ($0, file.mac) } })
        else { throw PassRatError.notFound }
        return (login, try open(sealed, mac, context))
    }

    /// Two Macs saved different passwords for the same login. Keeps this one and retires the other.
    /// It is saved as a new one, so if each Mac keeps a different one, both come back instead of neither.
    public func keep(id: String, context: LAContext) throws {
        if let item = contents.allLogins.first(where: { $0.id == id }), let theirs = contents.received?.logins.first(where: { $0.isSame(as: item) }) { try refuseReceived(theirs.id) }
        let opened = try openPassword(id: id, context: context)
        try save(site: opened.login.site, username: opened.login.username, password: opened.password)
    }

    // MARK: Sharing

    /// Macs with a version from before projects leave everything after `retired` out.
    struct Shared: Codable, Equatable {
        let logins: [SealedLogin]; let retired: Set<String>
        var projects: [Project]?; var secrets: [SealedSecret]?
        var name: String?
        var people: [Person]?
        var exposed: Set<String>?
        var files: [SealedFile]?
        /// Only in what a person gets: "member", the version of this format, and the owner's Macs.
        var kind: String?; var format: Int?; var owners: [Owner]?
        /// Only for a person's device that may change things.
        var edits: Edits?
        /// Where that Mac keeps its sync files, and when it wrote this one.
        var home: Sharing.Home?; var at: Date?
        /// Only between the owner's own Macs.
        var passkeys: [SealedPasskey]?
        var registrations: [SealedRegistration]?
        var wanted: [Wanted]?
        /// Also in what a person gets, when the owner shares them.
        var codes: [SealedCode]?
    }

    var shared: Shared { lock.withLock { Shared(logins: file.logins, retired: file.retired, projects: file.projects, secrets: file.secrets, people: file.people, exposed: file.exposed, files: file.files, passkeys: file.passkeys, registrations: file.registrations, wanted: file.wanted, codes: file.codes) } }

    /// The current contents, for the parts of the vault in other files.
    var contents: File { lock.withLock { file } }

    func thisMac(syncKey: Data) -> Mac {
        Mac(id: lock.withLock { file.mac }, name: name, publicKey: key.publicKey.x963Representation, syncKey: syncKey)
    }

    public var macs: [Mac] { lock.withLock { file.macs } }

    /// Lets other Macs open every password this one can open. Needs the person's approval.
    func approve(_ macs: [Mac], context: LAContext) throws {
        guard contents.retired.isDisjoint(with: macs.map(\.id)) else { throw PassRatError.wasRemoved }
        var done: Set<String> = []
        // Goes round again for a login that was saved while the person was approving.
        while true {
            let start = lock.withLock { file }
            let logins = try openAll(start.logins, start.mac, except: done, context), secrets = try openAll(start.secrets, start.mac, except: done, context)
            let files = try openAll(start.files, start.mac, except: done, context), passkeys = try openAll(start.allPasskeys, start.mac, except: done, context)
            let registrations = try openAll(start.allRegistrations, start.mac, except: done, context), codes = try openAll(start.allCodes, start.mac, except: done, context)
            if logins.isEmpty && secrets.isEmpty && files.isEmpty && passkeys.isEmpty && registrations.isEmpty && codes.isEmpty && macs.allSatisfy(start.macs.contains) { return }
            try change { next in
                next.macs.removeAll { old in macs.contains { $0.id == old.id } }
                next.macs += macs
                try Self.share(logins, in: &next.logins, with: macs)
                try Self.share(secrets, in: &next.secrets, with: macs)
                try Self.share(files, in: &next.files, with: macs)
                try Self.share(passkeys, in: &next.allPasskeys, with: macs)
                try Self.share(registrations, in: &next.allRegistrations, with: macs)
                try Self.share(codes, in: &next.allCodes, with: macs)
            }
            done.formUnion(logins.keys)
            done.formUnion(secrets.keys)
            done.formUnion(files.keys)
            done.formUnion(passkeys.keys)
            done.formUnion(registrations.keys)
            done.formUnion(codes.keys)
        }
    }

    private func openAll<T: Sealed>(_ items: [T], _ mac: String, except done: Set<String>, _ context: LAContext) throws -> [String: String] {
        var opened: [String: String] = [:]
        for item in items where item.seals[mac] != nil && !done.contains(item.id) { opened[item.id] = try open(item, mac, context) }
        return opened
    }

    private static func share<T: Sealed>(_ opened: [String: String], in items: inout [T], with macs: [Mac]) throws {
        for index in items.indices {
            guard let value = opened[items[index].id] else { continue }
            for mac in macs { items[index].seals[mac.id] = try seal(value, items[index], P256.KeyAgreement.PublicKey(x963Representation: mac.publicKey)) }
        }
    }

    static func join<T: Sealed>(_ theirs: [T], into mine: inout [T]) {
        for item in theirs where item.isValid {
            if let index = mine.firstIndex(where: { $0.id == item.id }) {
                guard mine[index].isSame(as: item) else { continue }
                mine[index].seals.merge(item.seals) { mine, _ in mine }
            } else { mine.append(item) }
        }
    }

    /// Takes in what an approved Mac has.
    func merge(_ other: Shared, from mac: Mac) throws {
        guard lock.withLock({ file.macs.contains(mac) }) else { return }
        try change { next in
            next.retired.formUnion(other.retired)
            Self.join(other.logins, into: &next.logins)
            Self.join(other.secrets ?? [], into: &next.secrets)
            Self.join(other.files ?? [], into: &next.files)
            Self.join(other.passkeys ?? [], into: &next.allPasskeys)
            Self.join(other.registrations ?? [], into: &next.allRegistrations)
            Self.join(other.codes ?? [], into: &next.allCodes)
            for item in other.wanted ?? [] where item.isValid && !next.allWanted.contains(where: { $0.id == item.id }) { next.allWanted.append(item) }
            for project in other.projects ?? [] where project.isValid {
                if let index = next.projects.firstIndex(where: { $0.id == project.id }) {
                    if project.isNewer(than: next.projects[index]) { next.projects[index] = project }
                } else { next.projects.append(project) }
            }
            for person in other.people ?? [] where person.isValid {
                if let index = next.people.firstIndex(where: { $0.id == person.id }) {
                    if person.isNewer(than: next.people[index]) { next.people[index] = person }
                } else { next.people.append(person) }
            }
            next.exposed.formUnion(other.exposed ?? [])
            next.dropRetired()
            if let name = other.name, !name.isEmpty, Self.isShowable(name), let index = next.macs.firstIndex(of: mac), next.macs[index].name != name {
                next.macs[index] = Mac(id: mac.id, name: name, publicKey: mac.publicKey, syncKey: mac.syncKey)
            }
        }
    }

    /// A copy of the vault file next to it, before something big changes. It stays encrypted.
    func saveCopy() throws { try saveCopy(contents, "vault-copy") }

    /// Keeps the last 20 of the ones made before a device changed something, and all from the last 30 days. Other copies are never deleted.
    func saveCopy(_ file: File, _ name: String) throws {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let folder = fileURL.deletingLastPathComponent(), manager = FileManager.default
        try Self.writePrivate(try JSONEncoder().encode(file), to: folder.appendingPathComponent("\(name)-\(stamp)\(name == "vault-copy" ? "" : "-" + UUID().uuidString.prefix(4)).json"))
        guard name != "vault-copy" else { return }
        let old = ((try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []).filter { $0.lastPathComponent.hasPrefix(name + "-") }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture) }.sorted { $0.1 > $1.1 }
        for (url, at) in old.dropFirst(20) where at < Date().addingTimeInterval(-30 * 86400) { try? manager.removeItem(at: url) }
    }

    /// Two Macs that held the same login before they were joined. Drops the copy when the passwords are equal.
    /// Every Mac keeps the lowest id, so two Macs doing this at once agree.
    func dropEqualCopies(context: LAContext) throws {
        let start = lock.withLock { file }
        let copies = try equalCopies(start.logins, start.mac, context).union(equalCopies(start.secrets, start.mac, context))
        try change { next in
            retire(&next, \.logins) { copies.contains($0.id) }
            retire(&next, \.secrets) { copies.contains($0.id) }
        }
    }

    private func equalCopies<T: Sealed>(_ items: [T], _ mac: String, _ context: LAContext) throws -> Set<String> {
        var kept: [(T, String)] = [], copies: Set<String> = []
        for item in items.sorted(by: { $0.id < $1.id }) where item.seals[mac] != nil && items.contains(where: { $0.id != item.id && $0.isSame(as: item) }) {
            let value = try open(item, mac, context)
            if kept.contains(where: { $0.0.isSame(as: item) && $0.1 == value }) { copies.insert(item.id) } else { kept.append((item, value)) }
        }
        return copies
    }

    /// Stops sharing. Logins this Mac can't open stay on the Mac that can.
    func forgetMacs() throws {
        try change { next in
            next.macs = []; next.people = []
            next.logins.removeAll { $0.seals[next.mac] == nil }
            for index in next.logins.indices { next.logins[index].seals = next.logins[index].seals.filter { $0.key == next.mac } }
            next.secrets.removeAll { $0.seals[next.mac] == nil }
            for index in next.secrets.indices { next.secrets[index].seals = next.secrets[index].seals.filter { $0.key == next.mac } }
            next.files.removeAll { $0.seals[next.mac] == nil }
            for index in next.files.indices { next.files[index].seals = next.files[index].seals.filter { $0.key == next.mac } }
            let mac = next.mac
            next.allPasskeys.removeAll { $0.seals[mac] == nil }
            for index in next.allPasskeys.indices { next.allPasskeys[index].seals = next.allPasskeys[index].seals.filter { $0.key == mac } }
            next.allRegistrations.removeAll { $0.seals[mac] == nil }
            for index in next.allRegistrations.indices { next.allRegistrations[index].seals = next.allRegistrations[index].seals.filter { $0.key == mac } }
            next.allCodes.removeAll { $0.seals[mac] == nil }
            for index in next.allCodes.indices { next.allCodes[index].seals = next.allCodes[index].seals.filter { $0.key == mac } }
        }
    }

    // MARK: Parts

    func readers<T: Sealed>(_ file: File, _ item: T) throws -> [(String, P256.KeyAgreement.PublicKey)] {
        try [(file.mac, key.publicKey)] + file.macs.map { ($0.id, try P256.KeyAgreement.PublicKey(x963Representation: $0.publicKey)) }
            + file.people.filter { $0.mayOpen(item) }.map { ($0.id, try P256.KeyAgreement.PublicKey(x963Representation: $0.publicKey)) }
    }

    static func seal<T: Sealed>(_ value: String, _ item: T, _ publicKey: P256.KeyAgreement.PublicKey) throws -> Seal {
        var sender = try HPKE.Sender(recipientKey: publicKey, ciphersuite: Scheme.suite, info: Scheme.info)
        let ciphertext = try sender.seal(Data(value.utf8), authenticating: item.binding)
        return Seal(encapsulatedKey: sender.encapsulatedKey, ciphertext: ciphertext)
    }

    func open<T: Sealed>(_ item: T, _ mac: String, _ context: LAContext) throws -> String {
        guard let seal = item.seals[mac] else { throw PassRatError.notReady }
        let data = try key.open(encapsulatedKey: seal.encapsulatedKey, ciphertext: seal.ciphertext, binding: item.binding, context: context)
        return String(decoding: data, as: UTF8.self)
    }

    func retire<T: Sealed>(_ file: inout File, _ list: WritableKeyPath<File, [T]>, where matches: (T) -> Bool) {
        file.retired.formUnion(file[keyPath: list].filter(matches).map(\.id))
        file[keyPath: list].removeAll(where: matches)
    }

    func change(_ edit: (inout File) throws -> Void) throws {
        let wrote = try lock.withLock {
            var next = file
            try edit(&next)
            guard next != file || zip(next.macs, file.macs).contains(where: { $0.name != $1.name }) else { return false }
            try Self.writePrivate(try JSONEncoder().encode(next), to: fileURL)
            let gone = Set(file.allFiles.map(\.id)).subtracting(next.allFiles.map(\.id))
            file = next
            for id in gone { try? FileManager.default.removeItem(at: contentURL(id)) }
            return true
        }
        if wrote { changed?() }
    }

    static func isShowable(_ text: String) -> Bool {
        text.count <= 200 && text.unicodeScalars.allSatisfy(isPlain)
    }
    public static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        ![.control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned].contains(scalar.properties.generalCategory)
    }

    /// The file from before vaults could be shared.
    private struct FirstFile: Codable {
        struct Item: Codable { let id, site, username: String; let encapsulatedKey, ciphertext: Data }
        let logins: [Item]
    }

    private static func read(_ url: URL) throws -> (file: File, version: Int) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (File(mac: UUID().uuidString.lowercased()), 0) }
        do {
            let data = try Data(contentsOf: url)
            struct Version: Codable { let version: Int }
            switch try JSONDecoder().decode(Version.self, from: data).version {
            case 1:
                var file = File(mac: UUID().uuidString.lowercased())
                file.logins = try JSONDecoder().decode(FirstFile.self, from: data).logins.map {
                    SealedLogin(id: $0.id, site: $0.site, username: $0.username, savedOn: deviceName ?? "Mac", savedAt: Date(),
                                seals: [file.mac: Seal(encapsulatedKey: $0.encapsulatedKey, ciphertext: $0.ciphertext)])
                }
                return (file, 1)
            case 2:
                let old = try JSONDecoder().decode(SecondFile.self, from: data)
                return (File(mac: old.mac, macs: old.macs, logins: old.logins, retired: old.retired), 2)
            case 3: // from before files
                var all = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
                all["files"] = [Any](); all["version"] = 4
                return (try JSONDecoder().decode(File.self, from: JSONSerialization.data(withJSONObject: all)), 3)
            case 4: return (try JSONDecoder().decode(File.self, from: data), 4)
            default: throw PassRatError.vaultDamaged("It was made by another version.")
            }
        } catch let error as PassRatError { throw error } catch {
            throw PassRatError.vaultDamaged("The file is damaged or unreadable.")
        }
    }

    /// Writes with owner-only permissions from the start, then swaps the file in whole.
    public static func writePrivate(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
