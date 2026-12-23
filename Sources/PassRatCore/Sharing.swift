import CryptoKit
import Foundation
import LocalAuthentication

/// Shares the vault between Macs through a folder that both can see, such as iCloud Drive.
///
/// Each Mac writes one file and only reads the others, so the folder never has two Macs editing the same
/// file. Every file is encrypted with a key made from the pairing code, so whoever runs the folder sees
/// no sites, usernames or passwords. The pairing code alone doesn't open passwords either: those are
/// sealed to the security chip of each approved Mac.
public final class Sharing {
    private struct Settings: Codable { let code: Data; let folder: String }
    private static let ending = "passrat-vault"

    private let vault: Vault
    private let settingsURL: URL
    /// Held for a whole operation, which can wait for the network or for Touch ID.
    private let lock = NSLock()
    private var settings: Settings? { didSet { tell { $0.folder = settings?.folder; $0.code = settings.map { Self.text($0.code) } } } }
    private var written: Vault.Shared?

    /// What a window shows. Reading it never waits.
    public struct State: Equatable {
        public var folder: String?
        public var code: String?
        /// Macs that know the code but have not been approved on this one.
        public var pending: [Mac] = []
        public var problem: String?
        public var isOn: Bool { code != nil }
        public init() {}
    }
    private let stateLock = NSLock()
    private var current = State()
    public var state: State { stateLock.withLock { current } }
    private func tell(_ edit: (inout State) -> Void) { stateLock.withLock { edit(&current) } }

    public init(vault: Vault, directory: URL) throws {
        self.vault = vault
        settingsURL = directory.appendingPathComponent("sharing.json")
        if FileManager.default.fileExists(atPath: settingsURL.path) {
            load(try JSONDecoder().decode(Settings.self, from: Data(contentsOf: settingsURL)))
        }
    }

    private func load(_ saved: Settings) { settings = saved } // apart from init, so the state follows

    /// Starts a new shared vault and returns the code for the other Mac.
    public func start(in folder: URL) throws -> String {
        try lock.withLock {
            var code = Data(count: 15)
            guard code.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 15, $0.baseAddress!) }) == errSecSuccess
            else { throw CocoaError(.featureUnsupported) }
            try use(Settings(code: code, folder: folder.path))
            try publish()
            return Self.text(code)
        }
    }

    /// Joins the vault another Mac shared. The Macs already in it still have to approve this one.
    public func join(_ typed: String, in folder: URL, context: LAContext) throws {
        guard let code = Self.bytes(typed) else { throw PassRatError.badCode }
        try lock.withLock {
            let next = Settings(code: code, folder: folder.path)
            let others = Self.others(next, except: vault.shared.mac.id)
            guard !others.isEmpty else { throw PassRatError.noSharedVault }
            try vault.approve(others.map(\.mac), context: context)
            try use(next)
            for other in others { try vault.merge(other) }
            try publish()
        }
    }

    /// Lets a waiting Mac open the passwords on this one.
    public func approve(_ mac: Mac, context: LAContext) throws {
        try lock.withLock {
            // Only the exact Mac the person saw, with the key it had then.
            guard let settings, let other = Self.others(settings, except: vault.shared.mac.id).first(where: { $0.mac == mac }) else { throw PassRatError.noSharedVault }
            try vault.approve([mac], context: context)
            try vault.merge(other)
            try vault.dropEqualCopies(context: context)
            tell { $0.pending.removeAll { $0 == mac } }
            try publish()
        }
    }

    /// Takes in changes from the other Macs and hands out this one's.
    public func sync() {
        lock.withLock {
            guard let settings else { return }
            do {
                let others = Self.others(settings, except: vault.shared.mac.id), known = vault.macs
                tell { $0.pending = others.map(\.mac).filter { !known.contains($0) } }
                for other in others where known.contains(other.mac) { try vault.merge(other) }
                try publish()
                tell { $0.problem = nil }
            } catch { tell { $0.problem = "The shared folder can't be used right now. Changes stay on this Mac until it can." } }
        }
    }

    public func stop() throws {
        try lock.withLock {
            guard let settings else { return }
            try? FileManager.default.removeItem(at: Self.file(settings, vault.shared.mac.id))
            try FileManager.default.removeItem(at: settingsURL)
            self.settings = nil; written = nil; tell { $0 = State() }
            try vault.forgetMacs()
        }
    }

    // MARK: Files

    private func use(_ next: Settings) throws {
        try FileManager.default.createDirectory(atPath: next.folder, withIntermediateDirectories: true)
        try Vault.writePrivate(try JSONEncoder().encode(next), to: settingsURL)
        settings = next; written = nil
    }

    private func publish() throws {
        guard let settings else { return }
        let now = vault.shared, url = Self.file(settings, now.mac.id)
        if now == written, FileManager.default.fileExists(atPath: url.path) { return }
        let box = try AES.GCM.seal(try JSONEncoder().encode(now), using: Self.key(settings.code), authenticating: Data(now.mac.id.utf8))
        try box.combined!.write(to: url, options: .atomic)
        written = now
    }

    private static func file(_ settings: Settings, _ mac: String) -> URL {
        URL(fileURLWithPath: settings.folder).appendingPathComponent("\(mac).\(ending)")
    }

    /// Files that don't open with the code, or that sit under another Mac's name, are ignored.
    private static func others(_ settings: Settings, except mine: String) -> [Vault.Shared] {
        let files = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: settings.folder), includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == ending }.compactMap { url in
            let id = url.deletingPathExtension().lastPathComponent
            guard id != mine, let data = try? Data(contentsOf: url), let box = try? AES.GCM.SealedBox(combined: data),
                  let plain = try? AES.GCM.open(box, using: key(settings.code), authenticating: Data(id.utf8)),
                  let shared = try? JSONDecoder().decode(Vault.Shared.self, from: plain),
                  shared.mac.id == id, Vault.isShowable(shared.mac.name),
                  (try? P256.KeyAgreement.PublicKey(x963Representation: shared.mac.publicKey)) != nil else { return nil }
            return shared
        }
    }

    private static func key(_ code: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: code), info: Data("passrat-sharing-v1".utf8), outputByteCount: 32)
    }

    // MARK: Pairing code: 120 random bits, without letters that look like numbers

    private static let letters = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func text(_ code: Data) -> String {
        let bits = code.flatMap { byte in (0..<8).map { (byte >> (7 - $0)) & 1 } }
        let out = stride(from: 0, to: bits.count, by: 5).map { letters[bits[$0..<$0 + 5].reduce(0) { $0 << 1 | Int($1) }] }
        return stride(from: 0, to: out.count, by: 4).map { String(out[$0..<$0 + 4]) }.joined(separator: "-")
    }

    static func bytes(_ typed: String) -> Data? {
        let clean = typed.uppercased().replacingOccurrences(of: "O", with: "0").replacingOccurrences(of: "I", with: "1").replacingOccurrences(of: "L", with: "1")
            .filter { $0 != "-" && !$0.isWhitespace }
        let values = clean.compactMap { letters.firstIndex(of: $0) }
        guard clean.count == 24, values.count == 24 else { return nil }
        let bits = values.flatMap { value in (0..<5).map { (value >> (4 - $0)) & 1 } }
        return Data(stride(from: 0, to: 120, by: 8).map { UInt8(bits[$0..<$0 + 8].reduce(0) { $0 << 1 | $1 }) })
    }
}
