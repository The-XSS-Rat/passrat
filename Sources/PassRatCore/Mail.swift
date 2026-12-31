import CryptoKit
import Foundation

// The sign-up inbox. The Worker takes mail in, encrypts it for this Mac and leaves it in the bucket. Only this Mac has the key
// that opens it. That key needs no Touch ID, because agents may always read this inbox, so it's only for lab and test accounts.

/// One mail. Everything in it was written by whoever sent it.
public struct Mail: Codable, Equatable, Identifiable {
    public let id: String
    public let at: Date
    public let from, to, subject, text: String
    /// The real addresses of the links, and only the names of the attachments.
    public let links, attachments: [String]
}

/// The inbox on this Mac: its key, the projects whose agents may read it, and the mails in the bucket.
public final class Mailbox {
    private struct Settings: Codable { var projects: Set<String> = [] }
    private struct PublicKey: Encodable { let key: Data }
    /// What is in a box.
    private struct Content: Decodable { let at: Double; let from, to, subject, text: String; let links, attachments: [String] }

    private static let keyFile = "mail-key.json", most = 500
    private let url: URL
    private let save: (Data) throws -> Void
    private let forget: () -> Void
    /// For what is in memory.
    private let lock = NSLock()
    /// Held while the bucket is used, so one thing happens at a time and each mail is fetched once.
    private let line = NSLock()
    private var key: P256.KeyAgreement.PrivateKey?
    private var settings: Settings
    /// The mails that were read, by file name. Nothing for a file that can't be opened, so it isn't fetched again.
    private var opened: [String: Mail?] = [:]

    /// The closures keep the private key, normally in the Keychain.
    public init(directory: URL, load: @escaping () -> Data?, save: @escaping (Data) throws -> Void, delete: @escaping () -> Void) {
        url = directory.appendingPathComponent("mailbox.json"); self.save = save; forget = delete
        key = load().flatMap { try? P256.KeyAgreement.PrivateKey(rawRepresentation: $0) }
        settings = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? Settings()
    }

    public var isOn: Bool { lock.withLock { key != nil } }
    /// The ids of the projects whose agents may read the inbox.
    public var projects: Set<String> { lock.withLock { settings.projects } }
    public func setProjects(_ projects: Set<String>) throws {
        try lock.withLock {
            let next = Settings(projects: projects)
            try Vault.writePrivate(try JSONEncoder().encode(next), to: url)
            settings = next
        }
    }

    /// Any environment of a ticked project counts.
    public func mayRead(_ agent: Agent) -> Bool { lock.withLock { key != nil && !settings.projects.isDisjoint(with: agent.grants.keys) } }

    // MARK: The bucket. All of this waits for the network, so don't call it on the main thread.

    /// Makes a new key pair. The Worker takes mail in as soon as the public key is in the bucket.
    public func turnOn(store: SyncStore) throws {
        try line.withLock {
            // A second key would leave the mails that are waiting unreadable.
            guard !isOn else { return }
            let new = P256.KeyAgreement.PrivateKey()
            try save(new.rawRepresentation)
            do { try store.write(Self.keyFile, try JSONEncoder().encode(PublicKey(key: new.publicKey.x963Representation))) } catch { forget(); throw error }
            lock.withLock { key = new }
        }
    }

    /// The Worker's key goes first, so nothing new comes in, and the private key last, so it can be tried again when the bucket can't be reached.
    public func turnOff(store: SyncStore) throws {
        try line.withLock {
            try store.delete(Self.keyFile)
            for name in try store.names() where name.hasPrefix("mail-") && name.hasSuffix(".bin") { try store.delete(name) }
            // The next time starts without access for anyone.
            try setProjects([])
            forget()
            lock.withLock { key = nil }
            opened = [:]
        }
    }

    /// Newest first. What isn't a mail for this Mac is left out.
    public func mails(store: SyncStore) throws -> [Mail] {
        try line.withLock {
            guard let key = lock.withLock({ key }) else { return [] }
            let there = Set(try store.names().filter { Self.id(of: $0) != nil })
            opened = opened.filter { there.contains($0.key) }
            for name in there where !opened.keys.contains(name) {
                // It can be gone by now.
                if let box = try store.read(name) { opened.updateValue(Self.open(box, id: Self.id(of: name)!, with: key), forKey: name) }
            }
            return Array(opened.values.compactMap { $0 }.sorted { ($0.at, $0.id) > ($1.at, $1.id) }.prefix(Self.most))
        }
    }

    public func delete(id: String, store: SyncStore) throws {
        try line.withLock { try store.delete("mail-\(id).bin"); opened["mail-\(id).bin"] = nil }
    }

    /// The id in the name of a mail's file. Nil for other files.
    private static func id(of name: String) -> String? {
        name.range(of: "^mail-[0-9a-f]{32}\\.bin$", options: .regularExpression) == nil ? nil : String(name.dropFirst(5).dropLast(4))
    }

    /// The box is the sender's one-time public key (65 bytes) and what AES-GCM made: 12 bytes to start with, the text and a tag of 16.
    static func open(_ box: Data, id: String, with key: P256.KeyAgreement.PrivateKey) -> Mail? {
        let theirs = Data(box.prefix(65)), info = Data("passrat-mail-v1".utf8) + theirs + key.publicKey.x963Representation
        guard let sender = try? P256.KeyAgreement.PublicKey(x963Representation: theirs), let shared = try? key.sharedSecretFromKeyAgreement(with: sender),
              let sealed = try? AES.GCM.SealedBox(combined: Data(box.dropFirst(65))),
              let plain = try? AES.GCM.open(sealed, using: shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: info, outputByteCount: 32), authenticating: Data("passrat-mail-v1 \(id)".utf8)),
              let mail = try? JSONDecoder().decode(Content.self, from: plain) else { return nil }
        return Mail(id: id, at: Date(timeIntervalSince1970: mail.at), from: mail.from, to: mail.to, subject: mail.subject, text: mail.text, links: mail.links, attachments: mail.attachments)
    }
}
