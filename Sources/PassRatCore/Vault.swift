import CryptoKit
import Foundation
import LocalAuthentication

/// What Claude may see about a login. There is no password in this type.
public struct Login: Codable, Equatable, Identifiable {
    public let id: String
    public let site: String
    public let username: String
}

struct SealedLogin: Codable {
    let id: String
    let site: String
    let username: String
    let encapsulatedKey: Data
    let ciphertext: Data

    var login: Login { Login(id: id, site: site, username: username) }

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
    private struct File: Codable { var version = 1; var logins: [SealedLogin] = [] }

    private let fileURL: URL
    private let key: VaultKey
    private var file: File
    private let lock = NSLock()

    public init(directory: URL, key: VaultKey) throws {
        fileURL = directory.appendingPathComponent("vault.json")
        self.key = key
        file = try Self.read(fileURL)
    }

    /// Opens the real vault, making its key the first time.
    public static func openOnThisMac(directory: URL) throws -> Vault {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let keyURL = directory.appendingPathComponent("key.bin")
        if !fm.fileExists(atPath: keyURL.path) {
            guard try read(directory.appendingPathComponent("vault.json")).logins.isEmpty else { throw PassRatError.keyMissing }
            try writePrivate(EnclaveKey.create(), to: keyURL)
        }
        return try Vault(directory: directory, key: EnclaveKey(blob: Data(contentsOf: keyURL)))
    }

    public func list() -> [Login] {
        lock.withLock { file.logins.map(\.login).sorted { ($0.site, $0.username) < ($1.site, $1.username) } }
    }

    public func login(id: String) -> Login? { list().first { $0.id == id } }

    /// Saves a login. The same site and username replaces the old password.
    @discardableResult
    public func save(site: String, username: String, password: String) throws -> Login {
        guard let origin = Origin.normalize(site) else { throw PassRatError.badSite }
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isShowable(name) else { throw PassRatError.badUsername }
        guard !password.isEmpty else { throw PassRatError.emptyPassword }
        return try lock.withLock {
            let id = file.logins.first { $0.site == origin && $0.username == name }?.id ?? UUID().uuidString.lowercased()
            var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: Scheme.suite, info: Scheme.info)
            let sealed = SealedLogin(
                id: id, site: origin, username: name, encapsulatedKey: sender.encapsulatedKey,
                ciphertext: try sender.seal(Data(password.utf8),
                                            authenticating: SealedLogin.binding(id: id, site: origin, username: name)))
            var next = file
            next.logins.removeAll { $0.id == id }
            next.logins.append(sealed)
            try commit(next)
            return sealed.login
        }
    }

    public func delete(id: String) throws {
        try lock.withLock {
            var next = file
            next.logins.removeAll { $0.id == id }
            try commit(next)
        }
    }

    /// Opens one password. With the real key this shows the system approval prompt.
    /// Only the filler and the backup call this; no reply to Claude is built from it.
    public func openPassword(id: String, context: LAContext) throws -> (login: Login, password: String) {
        guard let sealed = lock.withLock({ file.logins.first { $0.id == id } }) else { throw PassRatError.notFound }
        let data = try key.open(
            encapsulatedKey: sealed.encapsulatedKey, ciphertext: sealed.ciphertext,
            binding: SealedLogin.binding(id: sealed.id, site: sealed.site, username: sealed.username), context: context)
        return (sealed.login, String(decoding: data, as: UTF8.self))
    }

    static func isShowable(_ text: String) -> Bool {
        text.count <= 200 && !text.unicodeScalars.contains {
            [.control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned]
                .contains($0.properties.generalCategory)
        }
    }

    private func commit(_ next: File) throws {
        try Self.writePrivate(try JSONEncoder().encode(next), to: fileURL)
        file = next
    }

    private static func read(_ url: URL) throws -> File {
        guard FileManager.default.fileExists(atPath: url.path) else { return File() }
        do {
            let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
            guard file.version == 1 else { throw PassRatError.vaultDamaged("It was made by another version.") }
            return file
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
