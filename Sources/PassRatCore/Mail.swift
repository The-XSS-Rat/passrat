import CryptoKit
import Foundation

// The sign-up inbox. The Worker takes mail in, encrypts it for this Mac and leaves it in the bucket. Only this Mac has the key
// that opens it. Each device with a serial key gets a copy of its own, for the key in its security chip. This Mac's key needs no Touch ID, because agents may always read this inbox, so it's only for lab and test accounts.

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
    /// `readers` is the list the Worker has. Nil in a file from before there was one.
    private struct Settings: Codable { var on = false, projects: Set<String> = [], readers: [Reader]? }
    /// A device that gets a copy of each new mail.
    public struct Reader: Codable, Equatable {
        public let id: String
        /// Its sync key, 65 bytes.
        let key: Data
    }
    /// What the Worker encrypts for.
    private struct Keys: Codable {
        let key: Data; var devices: [Reader]?
    }
    /// What is in a box.
    private struct Content: Decodable { let at: Double; let from, to, subject, text: String; let links, attachments: [String] }

    private static let keyFile = "mail-key.json", most = 500
    /// How many devices the Worker writes a copy for.
    public static let mostReaders = 50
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
        try lock.withLock { var next = settings; next.projects = projects; try keep(next) }
    }
    /// The devices that get a copy of each new mail, as the Worker knows them.
    public var readers: [Reader] { lock.withLock { settings.readers ?? [] } }
    /// Call it with the lock.
    private func keep(_ next: Settings) throws {
        try Vault.writePrivate(try JSONEncoder().encode(next), to: url)
        settings = next
    }

    /// Any environment of a ticked project counts. Which environments a project still has isn't known here, so check that too.
    public func mayRead(_ agent: Agent) -> Bool { lock.withLock { key != nil && settings.projects.contains { agent.grants[$0]?.isEmpty == false } } }

    // MARK: The bucket. All of this waits for the network, so don't call it on the main thread.

    /// The Worker takes mail in as soon as the public key is in the bucket.
    public func turnOn(store: SyncStore, readers: [Reader] = []) throws {
        try line.withLock {
            // A second key would leave the mails that are waiting unreadable.
            guard !isOn else { return }
            // A key is left when an earlier try went wrong halfway. The Worker may have it, so it is used again.
            let new = load() ?? P256.KeyAgreement.PrivateKey()
            try save(new.rawRepresentation)
            do {
                try store.write(Self.keyFile, try JSONEncoder().encode(Keys(key: new.publicKey.x963Representation, devices: readers)))
                try lock.withLock { try keep(Settings(on: true, projects: settings.projects, readers: readers)); key = new }
            } catch {
                // A write that failed can still have arrived. The private key only goes once the Worker surely doesn't have the public one.
                if (try? store.delete(Self.keyFile)) != nil { forget() }
                throw error
            }
        }
    }

    /// Gives the Worker a new list of devices, and says whether it had to. Without a change it doesn't use the network. After a
    /// problem the next call does all of it again.
    public func share(with readers: [Reader], store: () throws -> SyncStore) throws -> Bool {
        try line.withLock {
            guard let mine = lock.withLock({ settings.readers == readers ? nil : key?.publicKey.x963Representation }) else { return false }
            let store = try store()
            // Another Mac may have turned the inbox on or off since. Then the key there isn't this Mac's, and the list isn't either.
            if let there = try store.read(Self.keyFile).flatMap({ try? JSONDecoder().decode(Keys.self, from: $0) }), there.key == mine {
                try store.write(Self.keyFile, try JSONEncoder().encode(Keys(key: mine, devices: readers)))
                // The Worker keeps giving a device the copies that are there, so those of a device that is off the list go.
                let ids = Set(readers.map(\.id))
                for name in try store.names() { if let device = Self.device(of: name), !ids.contains(device) { try store.delete(name) } }
            }
            try lock.withLock { var next = settings; next.readers = readers; try keep(next) }
            return true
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
            let names = try store.names(), there = Set(names.filter { Self.id(of: $0) != nil })
            tidy(names, there, store, key)
            opened = opened.filter { there.contains($0.key) }
            for name in there where !opened.keys.contains(name) {
                // It can be gone by now.
                if let box = try store.read(name) { opened.updateValue(try Self.open(box, id: Self.id(of: name)!, with: key), forKey: name) }
            }
            return Array(opened.values.compactMap { $0 }.sorted { ($0.at, $0.id) > ($1.at, $1.id) }.prefix(Self.most))
        }
    }

    /// The Worker reads the list of devices and then writes the copies, so one can still arrive after its mail was deleted here or its
    /// device was taken off the list. What can't be deleted now is tried again the next time.
    private func tidy(_ names: [String], _ there: Set<String>, _ store: SyncStore, _ key: P256.KeyAgreement.PrivateKey) {
        guard let ids = lock.withLock({ settings.readers.map { Set($0.map(\.id)) } }) else { return }
        let late = names.filter { name in Self.device(of: name).map { !ids.contains($0) || !there.contains("\(name.prefix(37)).bin") } == true }
        // Another Mac that turned the inbox on has a list of its own.
        guard !late.isEmpty, let file = try? store.read(Self.keyFile), let now = try? JSONDecoder().decode(Keys.self, from: file), now.key == key.publicKey.x963Representation else { return }
        for name in late { try? store.delete(name) }
    }

    public func delete(id: String, store: SyncStore) throws {
        try line.withLock {
            // This Mac's own goes last. While it is there, the person can try again.
            for name in try store.names() where name.hasPrefix("mail-\(id)-") && Self.device(of: name) != nil { try store.delete(name) }
            try store.delete("mail-\(id).bin"); opened["mail-\(id).bin"] = nil
        }
    }

    /// The device that a copy is for. Nil for other files.
    private static func device(of name: String) -> String? {
        name.range(of: "^mail-[0-9a-f]{32}-.+\\.bin$", options: .regularExpression) == nil ? nil : String(name.dropFirst(38).dropLast(4))
    }

    /// The id in the name of a mail's file. Nil for other files.
    private static func id(of name: String) -> String? {
        name.range(of: "^mail-[0-9a-f]{32}\\.bin$", options: .regularExpression) == nil ? nil : String(name.dropFirst(5).dropLast(4))
    }

    /// The box is the sender's one-time public key (65 bytes) and what AES-GCM made: 12 bytes to start with, the text and a tag of 16.
    /// Nil when it isn't the mail with this id for this key. A key that can't be used is thrown, so it never looks like a damaged box.
    static func open(_ box: Data, id: String, with key: SyncKey) throws -> Mail? {
        let theirs = Data(box.prefix(65)), info = Data("passrat-mail-v1".utf8) + theirs + key.publicKey.x963Representation
        guard let sender = try? P256.KeyAgreement.PublicKey(x963Representation: theirs) else { return nil }
        let shared = try key.sharedSecretFromKeyAgreement(with: sender)
        guard let sealed = try? AES.GCM.SealedBox(combined: Data(box.dropFirst(65))),
              let plain = try? AES.GCM.open(sealed, using: shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: info, outputByteCount: 32), authenticating: Data("passrat-mail-v1 \(id)".utf8)),
              let mail = try? JSONDecoder().decode(Content.self, from: plain) else { return nil }
        return Mail(id: id, at: Date(timeIntervalSince1970: mail.at), from: mail.from, to: mail.to, subject: mail.subject, text: mail.text, links: mail.links, attachments: mail.attachments)
    }
}

/// The mails on a device with a serial key: the newest 100 by their own date. It keeps its copies as they were fetched, so nothing
/// readable is on the disk. `Member` uses it one call at a time.
final class MailCopies {
    /// How many it shows, and how many it fetches at once, because the Worker counts requests.
    static let most = 100, atOnce = 20
    /// How long it waits after that, in seconds, however often the device syncs.
    static let pause: TimeInterval = 30
    /// No box from the Worker is larger, in bytes.
    static let largest = 300_000
    /// What isn't fetched again, by the name of the file.
    private struct Skipped: Codable, Equatable {
        /// Doesn't open or is too large.
        var bad: Set<String> = []
        /// Older than the newest 100. They count again once there are fewer.
        var pushed: Set<String> = []
    }
    private static let skippedFile = "skipped.json"
    private let folder: URL, key: SyncKey, now: () -> Date
    /// By the name of the file.
    private var opened: [String: Mail] = [:]
    private var skipped = Skipped()
    private var isRead = false
    private var last: Date?

    init(directory: URL, key: SyncKey, now: @escaping () -> Date = Date.init) { folder = directory.appendingPathComponent("mails"); self.key = key; self.now = now }

    /// Newest first.
    var mails: [Mail] { newest.map(\.value) }
    private var newest: [(key: String, value: Mail)] { opened.sorted { ($0.value.at, $0.value.id) > ($1.value.at, $1.value.id) } }
    private func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    private func id(_ name: String) -> String { String(name.dropFirst(5).prefix(32)) }
    private func isCopy(_ name: String, for device: String) -> Bool { name.range(of: "^mail-[0-9a-f]{32}-\(device)\\.bin$", options: .regularExpression) != nil }

    /// Opens what was kept, the first time. All of it is still at the Worker, so a file that is no use here is only deleted.
    func load(for device: String) throws {
        guard !isRead else { return }
        skipped = (try? Data(contentsOf: url(Self.skippedFile))).flatMap { try? JSONDecoder().decode(Skipped.self, from: $0) } ?? Skipped()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name != Self.skippedFile {
            let box = isCopy(name, for: device) ? try? Data(contentsOf: url(name)) : nil
            if let mail = try box.flatMap({ try Mailbox.open($0, id: id(name), with: key) }) { opened[name] = mail } else { drop(name) }
        }
        isRead = true
    }

    /// `list` is everything the Worker has for this device, so a mail that isn't in it any more goes here too: the owner deleted it, it
    /// got too old or this device was taken off the list. `at` is when it was uploaded, or 0 from an older Worker.
    func fetch(_ list: [(name: String, at: Double)], for device: String, _ get: (String) throws -> Data?) throws {
        let before = skipped, there = list.filter { isCopy($0.name, for: device) }
        let done = Result { try take(there, get) }
        let saved = Result { if skipped != before { try write(try JSONEncoder().encode(skipped), Self.skippedFile) } }
        // What went wrong first counts.
        try done.get(); try saved.get()
    }

    private func take(_ there: [(name: String, at: Double)], _ get: (String) throws -> Data?) throws {
        let names = Set(there.map(\.name))
        for name in Array(opened.keys) where !names.contains(name) { opened[name] = nil; drop(name) }
        skipped.bad.formIntersection(names); skipped.pushed.formIntersection(names)
        if opened.count < Self.most { skipped.pushed = [] }
        // Either way, so a clock that was set back doesn't stop it.
        if let last, abs(now().timeIntervalSince(last)) < Self.pause { return }
        let start = now()
        var asked = 0
        for (name, at) in there.sorted(by: { ($1.at, $0.name) < ($0.at, $1.name) }) where opened[name] == nil && !skipped.bad.contains(name) && !skipped.pushed.contains(name) {
            guard asked < Self.atOnce else { break }
            // A mail is dated before it is uploaded, so one uploaded before the oldest of 100 can't be among them.
            if at != 0, opened.count == Self.most, let oldest = newest.last, at < oldest.value.at.timeIntervalSince1970 { continue }
            asked += 1; last = start
            // It can be gone by now.
            guard let box = try get(name) else { continue }
            guard box.count <= Self.largest, let mail = try Mailbox.open(box, id: id(name), with: key) else { skipped.bad.insert(name); continue }
            try write(box, name)
            opened[name] = mail
            for (old, _) in newest.dropFirst(Self.most) { opened[old] = nil; skipped.pushed.insert(old); drop(old) }
        }
    }

    private func write(_ data: Data, _ name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Vault.writePrivate(data, to: url(name))
    }
    /// One that stays is looked at again after a restart.
    private func drop(_ name: String) { try? FileManager.default.removeItem(at: url(name)) }

    func forget() throws {
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        opened = [:]; skipped = Skipped(); last = nil
    }
}
