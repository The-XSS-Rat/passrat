import CryptoKit
import Foundation
import LocalAuthentication

/// Locks the sync files. It works without asking, because syncing runs by itself.
/// It can't open a password: those are sealed with the vault's own key.
public protocol SyncKey {
    var publicKey: P256.KeyAgreement.PublicKey { get }
    func sharedSecretFromKeyAgreement(with publicKeyShare: P256.KeyAgreement.PublicKey) throws -> SharedSecret
}
extension P256.KeyAgreement.PrivateKey: SyncKey {}
extension SecureEnclave.P256.KeyAgreement.PrivateKey: SyncKey {}

/// Shares the vault between Macs through a folder that both can see. In iCloud Drive that means Macs
/// signed in to the same Apple Account.
///
/// Each Mac writes one file for each Mac it approved, encrypted with a key that only those two can work
/// out from their security chips. No key is ever in the folder, and the folder never has two Macs
/// editing the same file. Passwords inside are sealed once more, to a key that needs Touch ID.
public final class Sharing {
    private struct Settings: Codable { let folder: String }
    private static let cardEnding = "passrat-mac", syncEnding = "passrat-sync"
    /// How long a click on Share keeps looking for another Mac.
    static let patience: TimeInterval = 30 * 60

    public struct State: Equatable {
        public var folder: String?
        public var looking = false
        /// Macs that also clicked Share, with the number both should show.
        public var found: [Found] = []
        /// Approved here, but this Mac is not approved there yet.
        public var waitingFor: [Mac] = []
        public var sharedWith: [Mac] = []
        public var problem: String?
        public var isOn: Bool { folder != nil }
        public init() {}
    }
    public struct Found: Equatable, Identifiable {
        public let mac: Mac
        public let number: String
        public var id: String { mac.id + number }
    }

    private let vault: Vault
    private let syncKey: SyncKey
    private let me: Mac
    private let settingsURL: URL
    /// Held for a whole operation, which can wait for the network or for Touch ID.
    private let lock = NSLock()
    private var settings: Settings?
    private var pairing: Pairing?
    private var lookingSince: Date?
    private var allowed: [Pairing.Match] = []
    private var linkedBefore: [Mac] = []
    private var pairKeys: [Data: SymmetricKey] = [:]
    private var written: [String: Vault.Shared] = [:]

    private let stateLock = NSLock()
    private var current = State()
    /// What a window shows. Reading it never waits.
    public var state: State { stateLock.withLock { current } }
    private func tell(_ edit: (inout State) -> Void) { stateLock.withLock { edit(&current) } }

    public init(vault: Vault, directory: URL, syncKey: SyncKey) {
        self.vault = vault
        self.syncKey = syncKey
        me = vault.thisMac(syncKey: syncKey.publicKey.x963Representation)
        settingsURL = directory.appendingPathComponent("sharing.json")
        settings = (try? Data(contentsOf: settingsURL)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
        // Sharing from 0.3.0, which used a typed code, never reached a second Mac.
        if vault.macs.allSatisfy({ $0.syncKey == nil }) { settings = nil }
        current.folder = settings?.folder
        current.waitingFor = settings == nil ? [] : vault.macs
    }

    public static func openOnThisMac(vault: Vault, directory: URL) throws -> Sharing {
        let url = directory.appendingPathComponent("sync.bin")
        if !FileManager.default.fileExists(atPath: url.path) {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &error)
            else { throw error!.takeRetainedValue() }
            try Vault.writePrivate(SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access).dataRepresentation, to: url)
        }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: Data(contentsOf: url))
        return Sharing(vault: vault, directory: directory, syncKey: key)
    }

    /// The one click. Starts looking for other Macs where the person clicked it too.
    public func share(in folder: URL) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let next = Settings(folder: folder.path)
            try Vault.writePrivate(try JSONEncoder().encode(next), to: settingsURL)
            settings = next; written = [:]
            pairing = Pairing(me: me); lookingSince = Date(); allowed = []
            linkedBefore = vault.macs.filter { read(from: $0) != nil }
            tell { $0.folder = next.folder; $0.looking = true; $0.found = [] }
        }
        sync()
    }

    /// Lets a found Mac open the passwords on this one. The person has compared the number and approved.
    public func approve(_ found: Found, context: LAContext) throws {
        try lock.withLock {
            let match = Pairing.Match(mac: found.mac, number: found.number)
            guard pairing?.matches.contains(match) == true else { throw PassRatError.notPaired }
            try vault.approve([found.mac], context: context)
            if let theirs = read(from: found.mac) { try vault.merge(theirs, from: found.mac) }
            try vault.dropEqualCopies(context: context)
            allowed.append(match)
        }
        sync()
    }

    /// Takes in changes from the other Macs and hands out this one's.
    public func sync() {
        lock.withLock {
            guard let settings else { return }
            do {
                var linked: [Mac] = []
                for mac in vault.macs {
                    guard let theirs = read(from: mac) else { continue }
                    try vault.merge(theirs, from: mac)
                    linked.append(mac)
                }
                try look(settings, linked: linked)
                let macs = vault.macs
                try publish(settings, to: macs)
                let matches = pairing?.matches ?? []
                tell {
                    $0.looking = pairing != nil
                    $0.found = matches.filter { !allowed.contains($0) }.map { Found(mac: $0.mac, number: $0.number) }
                    $0.sharedWith = linked
                    $0.waitingFor = macs.filter { !linked.contains($0) }
                    $0.problem = nil
                }
            } catch { tell { $0.problem = "The shared folder can't be used right now. Changes stay on this Mac until it can." } }
        }
    }

    public func stop() throws {
        try lock.withLock {
            guard let settings else { return }
            for url in files(settings) {
                let name = url.lastPathComponent
                if name == "\(me.id).\(Self.cardEnding)" || (url.pathExtension == Self.syncEnding && name.contains(me.id)) { try? FileManager.default.removeItem(at: url) }
            }
            try? FileManager.default.removeItem(at: settingsURL)
            self.settings = nil; pairing = nil; written = [:]
            tell { $0 = State() }
            try vault.forgetMacs()
        }
    }

    // MARK: Finding the other Mac

    private func look(_ settings: Settings, linked: [Mac]) throws {
        let mine = URL(fileURLWithPath: settings.folder).appendingPathComponent("\(me.id).\(Self.cardEnding)")
        if let pairing {
            let others = files(settings).filter { $0.pathExtension == Self.cardEnding && $0 != mine }.compactMap { url -> Card? in
                guard let data = try? Data(contentsOf: url), data.count < 1_000_000, let card = try? JSONDecoder().decode(Card.self, from: data),
                      card.id != me.id, "\(card.id).\(Self.cardEnding)" == url.lastPathComponent, UUID(uuidString: card.id) != nil,
                      !card.name.isEmpty, card.name.count <= 80, Vault.isShowable(card.name) else { return nil }
                return card
            }
            let open = others.filter { card in !linked.contains { $0.id == card.id } }
            // Done once a new Mac was approved on both sides and no other one is still looking.
            if (open.isEmpty && !linked.allSatisfy(linkedBefore.contains)) || Date().timeIntervalSince(lookingSince ?? .distantPast) > Self.patience {
                self.pairing = nil
            } else {
                let before = pairing.card
                pairing.step(open)
                if pairing.card != before || !FileManager.default.fileExists(atPath: mine.path) {
                    try JSONEncoder().encode(pairing.card).write(to: mine, options: .atomic)
                }
                return
            }
        }
        if FileManager.default.fileExists(atPath: mine.path) { try FileManager.default.removeItem(at: mine) }
    }

    // MARK: Sync files

    private func files(_ settings: Settings) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: settings.folder), includingPropertiesForKeys: nil)) ?? []
    }

    private func file(_ settings: Settings, from: String, to: String) -> URL {
        URL(fileURLWithPath: settings.folder).appendingPathComponent("\(from)_\(to).\(Self.syncEnding)")
    }

    private func key(for mac: Mac) throws -> SymmetricKey {
        guard let data = mac.syncKey else { throw PassRatError.notPaired }
        if let known = pairKeys[data] { return known }
        let key = try syncKey.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: data))
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("passrat-sharing-v2".utf8), outputByteCount: 32)
        pairKeys[data] = key
        return key
    }

    /// Nil when the file isn't there yet, or wasn't made by that Mac for this one.
    private func read(from mac: Mac) -> Vault.Shared? {
        guard let settings, let data = try? Data(contentsOf: file(settings, from: mac.id, to: me.id)),
              let box = try? AES.GCM.SealedBox(combined: data), let key = try? key(for: mac),
              let plain = try? AES.GCM.open(box, using: key, authenticating: Data("\(mac.id)>\(me.id)".utf8)) else { return nil }
        return try? JSONDecoder().decode(Vault.Shared.self, from: plain)
    }

    private func publish(_ settings: Settings, to macs: [Mac]) throws {
        let now = vault.shared
        for mac in macs where mac.syncKey != nil {
            let url = file(settings, from: me.id, to: mac.id)
            if written[mac.id] == now, FileManager.default.fileExists(atPath: url.path) { continue }
            let box = try AES.GCM.seal(try JSONEncoder().encode(now), using: key(for: mac), authenticating: Data("\(me.id)>\(mac.id)".utf8))
            try box.combined!.write(to: url, options: .atomic)
            written[mac.id] = now
        }
    }
}
