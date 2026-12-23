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

/// One saved password. It never changes: saving again makes a new one and retires the old.
/// The password is sealed once for each Mac that may open it.
struct SealedLogin: Codable, Equatable {
    let id: String
    let site: String
    let username: String
    let savedOn: String
    let savedAt: Date
    var seals: [String: Seal]

    func isSameLogin(as other: SealedLogin) -> Bool { site == other.site && username == other.username }

    /// Bound into the encryption, so editing the site or username in the file makes
    /// the password impossible to open.
    static func binding(id: String, site: String, username: String) -> Data {
        var out = Data()
        for part in [id, site, username] {
            let bytes = Data(part.utf8)
            withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(bytes)
        }
        return out
    }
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
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], &error)
        else { throw error!.takeRetainedValue() }
        return try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access).dataRepresentation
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
    struct File: Codable { var version = 2; var mac: String; var macs: [Mac] = []; var logins: [SealedLogin] = []; var retired: Set<String> = [] }

    private let fileURL: URL
    private let key: VaultKey
    private let name: String
    private var file: File
    private let lock = NSLock()
    /// Called after every change to the file.
    public var changed: (() -> Void)?

    public init(directory: URL, key: VaultKey, name: String = Host.current().localizedName ?? "This Mac") throws {
        fileURL = directory.appendingPathComponent("vault.json")
        self.key = key
        self.name = Self.isShowable(name) ? name : "Mac"
        let (found, isNew) = try Self.read(fileURL)
        file = found
        // This Mac's id has to stay the same from the start.
        if isNew { try Self.writePrivate(try JSONEncoder().encode(file), to: fileURL) }
    }

    /// Opens the real vault, making its key the first time.
    public static func openOnThisMac(directory: URL) throws -> Vault {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let keyURL = directory.appendingPathComponent("key.bin")
        if !fm.fileExists(atPath: keyURL.path) {
            guard try read(directory.appendingPathComponent("vault.json")).file.logins.isEmpty else { throw PassRatError.keyMissing }
            try writePrivate(EnclaveKey.create(), to: keyURL)
        }
        return try Vault(directory: directory, key: EnclaveKey(blob: Data(contentsOf: keyURL)))
    }

    public func list() -> [Login] {
        lock.withLock {
            file.logins.map { login in
                let others = file.logins.filter { $0.isSameLogin(as: login) }.count > 1
                return Login(id: login.id, site: login.site, username: login.username,
                             ready: login.seals[file.mac] != nil,
                             version: others ? "saved on \(login.savedOn), \(login.savedAt.formatted(date: .abbreviated, time: .shortened))" : nil)
            }.sorted { ($0.site, $0.username, $0.version ?? "", $0.id) < ($1.site, $1.username, $1.version ?? "", $1.id) }
        }
    }

    public func login(id: String) -> Login? { list().first { $0.id == id } }

    /// Saves a login for this Mac and every Mac that shares the vault. The same site and username
    /// replaces the old password.
    @discardableResult
    public func save(site: String, username: String, password: String) throws -> Login {
        guard let origin = Origin.normalize(site) else { throw PassRatError.badSite }
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isShowable(name) else { throw PassRatError.badUsername }
        guard !password.isEmpty else { throw PassRatError.emptyPassword }
        let id = UUID().uuidString.lowercased()
        try change { next in
            var login = SealedLogin(id: id, site: origin, username: name, savedOn: self.name, savedAt: Date(), seals: [:])
            for (mac, publicKey) in try readers(next) { login.seals[mac] = try Self.seal(password, login, publicKey) }
            retire(&next) { $0.isSameLogin(as: login) }
            next.logins.append(login)
        }
        return self.login(id: id)!
    }

    public func delete(id: String) throws { try change { next in retire(&next) { $0.id == id } } }

    /// Opens one password. With the real key this shows the system approval prompt.
    /// Only the filler, the backup and sharing call this; no reply to Claude is built from it.
    public func openPassword(id: String, context: LAContext) throws -> (login: Login, password: String) {
        guard let login = login(id: id), let (sealed, mac) = lock.withLock({ file.logins.first { $0.id == id }.map { ($0, file.mac) } })
        else { throw PassRatError.notFound }
        return (login, try open(sealed, mac, context))
    }

    /// Two Macs saved different passwords for the same login. Keeps this one and retires the other.
    /// It is saved as a new one, so if each Mac keeps a different one, both come back instead of neither.
    public func keep(id: String, context: LAContext) throws {
        let opened = try openPassword(id: id, context: context)
        try save(site: opened.login.site, username: opened.login.username, password: opened.password)
    }

    // MARK: Sharing

    struct Shared: Codable, Equatable { let logins: [SealedLogin]; let retired: Set<String> }

    var shared: Shared { lock.withLock { Shared(logins: file.logins, retired: file.retired) } }

    func thisMac(syncKey: Data) -> Mac {
        Mac(id: lock.withLock { file.mac }, name: name, publicKey: key.publicKey.x963Representation, syncKey: syncKey)
    }

    public var macs: [Mac] { lock.withLock { file.macs } }

    /// Lets other Macs open every password this one can open. Needs the person's approval.
    func approve(_ macs: [Mac], context: LAContext) throws {
        var done: Set<String> = []
        // Goes round again for a login that was saved while the person was approving.
        while true {
            let start = lock.withLock { file }
            let todo = start.logins.filter { $0.seals[start.mac] != nil && !done.contains($0.id) }
            if todo.isEmpty && macs.allSatisfy(start.macs.contains) { return }
            var opened: [String: String] = [:]
            for login in todo { opened[login.id] = try open(login, start.mac, context) }
            try change { next in
                next.macs.removeAll { old in macs.contains { $0.id == old.id } }
                next.macs += macs
                for index in next.logins.indices {
                    guard let password = opened[next.logins[index].id] else { continue }
                    for mac in macs {
                        let publicKey = try P256.KeyAgreement.PublicKey(x963Representation: mac.publicKey)
                        next.logins[index].seals[mac.id] = try Self.seal(password, next.logins[index], publicKey)
                    }
                }
            }
            done.formUnion(opened.keys)
        }
    }

    /// Takes in what an approved Mac has.
    func merge(_ other: Shared, from mac: Mac) throws {
        guard lock.withLock({ file.macs.contains(mac) }) else { return }
        try change { next in
            next.retired.formUnion(other.retired)
            for login in other.logins where Origin.normalize(login.site) == login.site && Self.isShowable(login.username) && Self.isShowable(login.savedOn) {
                if let index = next.logins.firstIndex(where: { $0.id == login.id }) {
                    guard next.logins[index].isSameLogin(as: login) else { continue }
                    next.logins[index].seals.merge(login.seals) { mine, _ in mine }
                } else { next.logins.append(login) }
            }
            next.logins.removeAll { next.retired.contains($0.id) }
        }
    }

    /// Two Macs that held the same login before they were joined. Drops the copy when the passwords are equal.
    /// Every Mac keeps the lowest id, so two Macs doing this at once agree.
    func dropEqualCopies(context: LAContext) throws {
        let start = lock.withLock { file }
        var kept: [String: String] = [:], copies: Set<String> = []
        for login in start.logins.sorted(by: { $0.id < $1.id })
        where login.seals[start.mac] != nil && start.logins.contains(where: { $0.id != login.id && $0.isSameLogin(as: login) }) {
            let password = try open(login, start.mac, context)
            let same = [login.site, login.username, password].joined(separator: "\n")
            if kept[same] == nil { kept[same] = login.id } else { copies.insert(login.id) }
        }
        try change { next in retire(&next) { copies.contains($0.id) } }
    }

    /// Stops sharing. Logins this Mac can't open stay on the Mac that can.
    func forgetMacs() throws {
        try change { next in
            next.macs = []
            next.logins.removeAll { $0.seals[next.mac] == nil }
            for index in next.logins.indices { next.logins[index].seals = next.logins[index].seals.filter { $0.key == next.mac } }
        }
    }

    // MARK: Parts

    private func readers(_ file: File) throws -> [(String, P256.KeyAgreement.PublicKey)] {
        try [(file.mac, key.publicKey)] + file.macs.map { ($0.id, try P256.KeyAgreement.PublicKey(x963Representation: $0.publicKey)) }
    }

    private static func seal(_ password: String, _ login: SealedLogin, _ publicKey: P256.KeyAgreement.PublicKey) throws -> Seal {
        var sender = try HPKE.Sender(recipientKey: publicKey, ciphersuite: Scheme.suite, info: Scheme.info)
        let ciphertext = try sender.seal(Data(password.utf8), authenticating: SealedLogin.binding(id: login.id, site: login.site, username: login.username))
        return Seal(encapsulatedKey: sender.encapsulatedKey, ciphertext: ciphertext)
    }

    private func open(_ login: SealedLogin, _ mac: String, _ context: LAContext) throws -> String {
        guard let seal = login.seals[mac] else { throw PassRatError.notReady }
        let data = try key.open(encapsulatedKey: seal.encapsulatedKey, ciphertext: seal.ciphertext,
                                binding: SealedLogin.binding(id: login.id, site: login.site, username: login.username), context: context)
        return String(decoding: data, as: UTF8.self)
    }

    private func retire(_ file: inout File, where matches: (SealedLogin) -> Bool) {
        file.retired.formUnion(file.logins.filter(matches).map(\.id))
        file.logins.removeAll(where: matches)
    }

    private func change(_ edit: (inout File) throws -> Void) throws {
        let wrote = try lock.withLock {
            var next = file
            try edit(&next)
            guard next.logins != file.logins || next.retired != file.retired || next.macs != file.macs else { return false }
            try Self.writePrivate(try JSONEncoder().encode(next), to: fileURL)
            file = next
            return true
        }
        if wrote { changed?() }
    }

    static func isShowable(_ text: String) -> Bool {
        text.count <= 200 && !text.unicodeScalars.contains {
            [.control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned]
                .contains($0.properties.generalCategory)
        }
    }

    /// The file from before vaults could be shared.
    private struct FirstFile: Codable {
        struct Item: Codable { let id, site, username: String; let encapsulatedKey, ciphertext: Data }
        let logins: [Item]
    }

    private static func read(_ url: URL) throws -> (file: File, isNew: Bool) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (File(mac: UUID().uuidString.lowercased()), true) }
        do {
            let data = try Data(contentsOf: url)
            struct Version: Codable { let version: Int }
            switch try JSONDecoder().decode(Version.self, from: data).version {
            case 1:
                var file = File(mac: UUID().uuidString.lowercased())
                file.logins = try JSONDecoder().decode(FirstFile.self, from: data).logins.map {
                    SealedLogin(id: $0.id, site: $0.site, username: $0.username, savedOn: Host.current().localizedName ?? "Mac", savedAt: Date(),
                                seals: [file.mac: Seal(encapsulatedKey: $0.encapsulatedKey, ciphertext: $0.ciphertext)])
                }
                return (file, true)
            case 2: return (try JSONDecoder().decode(File.self, from: data), false)
            default: throw PassRatError.vaultDamaged("It was made by another version.")
            }
        } catch let error as PassRatError { throw error } catch {
            throw PassRatError.vaultDamaged("The file is damaged or unreadable.")
        }
    }

    /// Writes with owner-only permissions from the start, then swaps the file in whole.
    static func writePrivate(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
