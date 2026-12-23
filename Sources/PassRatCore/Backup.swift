import CommonCrypto
import CryptoKit
import Foundation
import LocalAuthentication

/// A backup is locked with a passphrase, because the normal key cannot leave this Mac.
/// It is also how logins move to another Mac.
public enum Backup {
    private struct Item: Codable { let site, username, password: String }
    private struct Envelope: Codable { let passrat: Int; let rounds: Int; let salt: Data; let box: Data }
    static let rounds = 1_000_000

    public static func export(_ vault: Vault, passphrase: String, context: LAContext) throws -> Data {
        guard passphrase.count >= 14 else { throw PassRatError.shortPassphrase }
        let logins = vault.list()
        guard logins.allSatisfy({ $0.version == nil }) else { throw PassRatError.twoVersions }
        guard logins.allSatisfy(\.ready) else { throw PassRatError.notReady }
        let items = try logins.map { login -> Item in
            let opened = try vault.openPassword(id: login.id, context: context)
            return Item(site: login.site, username: login.username, password: opened.password)
        }
        var salt = Data(count: 16)
        guard salt.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess
        else { throw CocoaError(.featureUnsupported) }
        let box = try AES.GCM.seal(try JSONEncoder().encode(items), using: derive(passphrase, salt, rounds)).combined!
        return try JSONEncoder().encode(Envelope(passrat: 1, rounds: rounds, salt: salt, box: box))
    }

    /// Adds logins that are not in the vault yet. Never overwrites one that is.
    public static func restore(_ data: Data, passphrase: String, into vault: Vault) throws -> (added: Int, skipped: Int) {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data), envelope.passrat == 1,
              (rounds...10_000_000).contains(envelope.rounds) else { throw PassRatError.badBackup }
        guard let sealed = try? AES.GCM.SealedBox(combined: envelope.box),
              let plain = try? AES.GCM.open(sealed, using: derive(passphrase, envelope.salt, envelope.rounds)),
              let items = try? JSONDecoder().decode([Item].self, from: plain) else { throw PassRatError.wrongPassphrase }
        var added = 0, skipped = 0
        for item in items {
            if vault.list().contains(where: { $0.site == item.site && $0.username == item.username }) { skipped += 1; continue }
            try vault.save(site: item.site, username: item.username, password: item.password)
            added += 1
        }
        return (added, skipped)
    }

    private static func derive(_ passphrase: String, _ salt: Data, _ rounds: Int) throws -> SymmetricKey {
        var out = [UInt8](repeating: 0, count: 32)
        let secret = Array(passphrase.precomposedStringWithCanonicalMapping.utf8CString.dropLast())
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), secret, secret.count, [UInt8](salt), salt.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), &out, out.count)
        guard status == kCCSuccess else { throw CocoaError(.featureUnsupported) }
        return SymmetricKey(data: out)
    }
}
