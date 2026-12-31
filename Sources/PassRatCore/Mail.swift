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

public enum MailboxProblem: LocalizedError, Equatable {
    case stillInBucket
    public var errorDescription: String? {
        "The inbox is off on this Mac, but its mails and key are still in the bucket, so the Worker may keep taking mail that nobody can open until you turn the inbox on again or delete those files."
    }
}

/// The inbox on this Mac: its key, the projects whose agents may read it, and the mails in the bucket.
public final class Mailbox {
    /// `on` decides whether the inbox is on, so a key that couldn't be deleted doesn't turn it on again after a restart.
    private struct Settings: Codable { var on = false, projects: Set<String> = [] }
    private struct PublicKey: Encodable { let key: Data }
    /// What is in a box.
    private struct Content: Decodable { let at: Double; let from, to, subject, text: String; let links, attachments: [String] }

    private static let keyFile = "mail-key.json", most = 500
    private let url: URL
    private let load: () -> P256.KeyAgreement.PrivateKey?
    private let save: (Data) throws -> Void
    private let forget: () -> Void
    /// For what is in memory.
    private let lock = NSLock()
    /// Held while the bucket is used, so one thing happens at a time and each mail is fetched once.
    private let line = NSLock()
    /// Only while the inbox is on.
    private var key: P256.KeyAgreement.PrivateKey?
    private var settings: Settings
    /// The mails that were read, by file name. Nothing for a file that can't be opened, so it isn't fetched again.
    private var opened: [String: Mail?] = [:]

    /// The closures keep the private key, normally in the Keychain.
    public init(directory: URL, load: @escaping () -> Data?, save: @escaping (Data) throws -> Void, delete: @escaping () -> Void) {
        url = directory.appendingPathComponent("mailbox.json"); self.save = save; forget = delete
        self.load = { load().flatMap { try? P256.KeyAgreement.PrivateKey(rawRepresentation: $0) } }
        settings = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? Settings()
        key = settings.on ? self.load() : nil
    }

    public var isOn: Bool { lock.withLock { key != nil } }
    /// The ids of the projects whose agents may read the inbox.
    public var projects: Set<String> { lock.withLock { settings.projects } }
    public func setProjects(_ projects: Set<String>) throws {
        try lock.withLock { try keep(Settings(on: settings.on, projects: projects)) }
    }
    /// Call it with the lock.
    private func keep(_ next: Settings) throws {
        try Vault.writePrivate(try JSONEncoder().encode(next), to: url)
        settings = next
    }

    /// Any environment of a ticked project counts. Which environments a project still has isn't known here, so check that too.
    public func mayRead(_ agent: Agent) -> Bool { lock.withLock { key != nil && settings.projects.contains { agent.grants[$0]?.isEmpty == false } } }

    // MARK: The bucket. All of this waits for the network, so don't call it on the main thread.

    /// The Worker takes mail in as soon as the public key is in the bucket.
    public func turnOn(store: SyncStore) throws {
        try line.withLock {
            // A second key would leave the mails that are waiting unreadable.
            guard !isOn else { return }
            // A key is left when an earlier try went wrong halfway. The Worker may have it, so it is used again.
            let new = load() ?? P256.KeyAgreement.PrivateKey()
            try save(new.rawRepresentation)
            do {
                try store.write(Self.keyFile, try JSONEncoder().encode(PublicKey(key: new.publicKey.x963Representation)))
                try lock.withLock { try keep(Settings(on: true, projects: settings.projects)); key = new }
            } catch {
                // A write that failed can still have arrived. The private key only goes once the Worker surely doesn't have the public one.
                if (try? store.delete(Self.keyFile)) != nil { forget() }
                throw error
            }
        }
    }

    /// This Mac always ends up off, without access for anyone, also when there is no bucket any more or it can't be reached.
    /// Then `stillInBucket` says what is left there. The Worker's key goes first, so nothing new comes in.
    public func turnOff(store: () throws -> SyncStore) throws {
        try line.withLock {
            let cleaned = Result {
                let store = try store()
                try store.delete(Self.keyFile)
                for name in try store.names() where name.hasPrefix("mail-") && name.hasSuffix(".bin") { try store.delete(name) }
            }
            // Without the file it is off. Deleting that also works on a full disk.
            lock.withLock { try? FileManager.default.removeItem(at: url); settings = Settings(); key = nil }
            forget(); opened = [:]
            guard case .success = cleaned else { throw MailboxProblem.stillInBucket }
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
