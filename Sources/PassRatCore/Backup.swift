import CommonCrypto
import CryptoKit
import Foundation
import LocalAuthentication

/// A backup is locked with a passphrase, because the normal key cannot leave this Mac.
/// It is also how logins move to another Mac.
public enum Backup {
    private struct Item: Codable { let site, username, password: String }
    private struct Folder: Codable { let name: String; let environments: [String]; let secrets: [Value]; var files: [Content]? }
    private struct Content: Codable { let name: String; let data: Data }
    private struct Value: Codable { let environment, name, value: String }
    private struct Everything: Codable { let logins: [Item]; let projects: [Folder]; var passkeys: [Vault.PlainPasskey]?; var registration: Registration?; var codes: [CodeKey]? }
    /// Version 1 has only logins.
    private struct Envelope: Codable { let passrat: Int; let rounds: Int; let salt: Data; let box: Data }
    static let rounds = 1_000_000

    public static func export(_ vault: Vault, passphrase: String, files: Bool = true, context: LAContext) throws -> Data {
        guard passphrase.count >= 14 else { throw PassRatError.shortPassphrase }
        // What another device shared stays with that device.
        let logins = vault.list().filter { !$0.received }
        guard logins.allSatisfy({ $0.version == nil }) else { throw PassRatError.twoVersions }
        guard logins.allSatisfy(\.ready) else { throw PassRatError.notReady }
        let items = try logins.map { login -> Item in
            let opened = try vault.openPassword(id: login.id, context: context)
            return Item(site: login.site, username: login.username, password: opened.password)
        }
        guard vault.codes.allSatisfy(\.ready) else { throw PassRatError.notReady }
        let projects = try vault.projects.filter { !$0.received }.map { project -> Folder in
            let secrets = vault.secrets(project: project.id).filter { !$0.received }
            guard secrets.allSatisfy({ !$0.twoVersions }) else { throw PassRatError.twoVersions }
            guard secrets.allSatisfy(\.ready) else { throw PassRatError.notReady }
            let kept = files ? vault.files(project: project.id).filter { !$0.received } : []
            guard kept.allSatisfy({ !$0.twoVersions }) else { throw PassRatError.twoVersions }
            guard kept.allSatisfy(\.ready) else { throw PassRatError.notReady }
            return Folder(name: project.name, environments: project.environments, secrets: try secrets.map {
                Value(environment: $0.environment, name: $0.name, value: try vault.openSecrets(ids: [$0.id], context: context)[$0.name]!)
            }, files: try kept.map { let opened = try vault.openFile(id: $0.id, context: context); return Content(name: opened.name, data: opened.data) })
        }
        var salt = Data(count: 16)
        guard salt.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess
        else { throw CocoaError(.featureUnsupported) }
        let box = try AES.GCM.seal(try JSONEncoder().encode(Everything(logins: items, projects: projects, passkeys: vault.openPasskeys(context: context), registration: vault.hasRegistration ? vault.openRegistration(context: context) : nil, codes: vault.openCodes(context: context))), using: derive(passphrase, salt, rounds)).combined!
        return try JSONEncoder().encode(Envelope(passrat: projects.contains { $0.files?.isEmpty == false } ? 3 : 2, rounds: rounds, salt: salt, box: box))
    }

    /// Adds logins and secrets that are not in the vault yet. Never overwrites one that is.
    public static func restore(_ data: Data, passphrase: String, into vault: Vault) throws -> (added: Int, skipped: Int) {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data), [1, 2, 3].contains(envelope.passrat),
              (rounds...10_000_000).contains(envelope.rounds) else { throw PassRatError.badBackup }
        guard let sealed = try? AES.GCM.SealedBox(combined: envelope.box),
              let plain = try? AES.GCM.open(sealed, using: derive(passphrase, envelope.salt, envelope.rounds)),
              let all = envelope.passrat == 1 ? (try? JSONDecoder().decode([Item].self, from: plain)).map({ Everything(logins: $0, projects: []) })
                : try? JSONDecoder().decode(Everything.self, from: plain) else { throw PassRatError.wrongPassphrase }
        let have = vault.list()
        let new = all.logins.filter { item in !have.contains { $0.site == item.site && $0.username == item.username } }
        try vault.save(new.map { Vault.NewLogin(site: $0.site, username: $0.username, password: $0.password) })
        var added = new.count, skipped = all.logins.count - new.count
        for folder in all.projects {
            let project = try vault.projects.first { $0.name.lowercased() == folder.name.lowercased() } ?? vault.addProject(name: folder.name, environments: folder.environments)
            let have = vault.secrets(project: project.id)
            for (environment, values) in Dictionary(grouping: folder.secrets, by: \.environment) {
                let new = values.filter { value in !have.contains { $0.environment == environment && $0.name == value.name } }
                if !new.isEmpty { try vault.saveSecrets(new.map { Vault.NewSecret(name: $0.name, value: $0.value) }, project: project.id, environment: environment) }
                added += new.count; skipped += values.count - new.count
            }
            let names = vault.files(project: project.id).map(\.name)
            for file in folder.files ?? [] {
                if names.contains(file.name) { skipped += 1 } else { try vault.addFile(file.data, name: file.name, project: project.id); added += 1 }
            }
        }
        let passkeys = all.passkeys ?? [], fresh = try vault.addPasskeys(passkeys)
        added += fresh; skipped += passkeys.count - fresh
        if let registration = all.registration {
            if vault.hasRegistration { skipped += 1 } else { try vault.saveRegistration(registration); added += 1 }
        }
        let codes = all.codes ?? [], restored = try vault.restoreCodes(codes)
        added += restored; skipped += codes.count - restored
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
