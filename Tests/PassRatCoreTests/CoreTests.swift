import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// Stands in for the Secure Enclave, which needs a person to approve each use.
final class SoftKey: VaultKey {
    let key = P256.KeyAgreement.PrivateKey()
    var opens = 0
    var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
    func open(encapsulatedKey: Data, ciphertext: Data, binding: Data, context: LAContext) throws -> Data {
        opens += 1
        var r = try HPKE.Recipient(privateKey: key, ciphersuite: Scheme.suite, info: Scheme.info, encapsulatedKey: encapsulatedKey)
        return try r.open(ciphertext, authenticating: binding)
    }
}

final class CoreTests: XCTestCase {
    var dir: URL!
    let key = SoftKey(), secret = "made-up-NOTREAL-é-\"7\""
    var file: URL { dir.appendingPathComponent("vault.json") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testOrigins() {
        XCTAssertEqual(Origin.normalize("Example.com/login?x=1"), "https://example.com")
        XCTAssertEqual(Origin.normalize("https://example.com:443"), "https://example.com")
        XCTAssertEqual(Origin.normalize("https://example.com.:8443"), "https://example.com:8443")
        XCTAssertEqual(Origin.normalize("http://localhost:3000"), "http://localhost:3000")
        for bad in ["http://example.com", "javascript:alert(1)", "https://good.com@evil.com", "file:///etc/passwd", "", "https://", "data:text/html,x"] {
            XCTAssertNil(Origin.normalize(bad), bad)
        }
        XCTAssertNil(Origin.ofPage("example.com"))
        XCTAssertNil(Origin.ofPage("about:blank"))
        XCTAssertNotEqual(Origin.normalize("https://раypal.com"), "https://paypal.com")
        XCTAssertNotEqual(Origin.normalize("https://login.example.com"), Origin.normalize("https://example.com"))
        XCTAssertNotEqual(Origin.normalize("https://example.com.evil.com"), Origin.normalize("https://example.com"))
    }

    func testSaveAndReopenWithoutLeaking() throws {
        let vault = try Vault(directory: dir, key: key)
        let login = try vault.save(site: "example.com", username: "rat", password: secret)
        XCTAssertEqual(key.opens, 0, "saving must not need the private key")
        let raw = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(raw.contains("NOTREAL"))
        XCTAssertFalse(raw.contains(Data(secret.utf8).base64EncodedString()))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(vault.list()), as: UTF8.self).contains("NOTREAL"))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let again = try Vault(directory: dir, key: key)
        XCTAssertEqual(try again.openPassword(id: login.id, context: LAContext()).password, secret)
    }

    func testMovingAPasswordToAnotherSiteBreaksIt() throws {
        let vault = try Vault(directory: dir, key: key)
        let login = try vault.save(site: "example.com", username: "rat", password: secret)
        for (from, to) in [("example.com", "evilsite.com"), ("\"rat\"", "\"cat\"")] {
            let original = try Data(contentsOf: file)
            let text = String(decoding: original, as: UTF8.self)
            XCTAssertTrue(text.contains(from))
            try Data(text.replacingOccurrences(of: from, with: to).utf8).write(to: file)
            let changed = try Vault(directory: dir, key: key)
            XCTAssertThrowsError(try changed.openPassword(id: login.id, context: LAContext()))
            try original.write(to: file)
        }
    }

    func testReplaceDeleteAndBadInput() throws {
        let vault = try Vault(directory: dir, key: key)
        let a = try vault.save(site: "example.com", username: "rat", password: "one")
        let b = try vault.save(site: "https://example.com/", username: " rat ", password: "two")
        XCTAssertEqual(vault.list().map(\.id), [b.id])
        XCTAssertThrowsError(try vault.openPassword(id: a.id, context: LAContext()))
        XCTAssertEqual(try vault.openPassword(id: b.id, context: LAContext()).password, "two")
        XCTAssertThrowsError(try vault.save(site: "example.com", username: "rat\u{202E}", password: "x"))
        XCTAssertThrowsError(try vault.save(site: "example.com", username: "rat\nevil", password: "x"))
        XCTAssertThrowsError(try vault.save(site: "example.com", username: "rat", password: ""))
        try vault.delete(id: b.id)
        XCTAssertTrue(try Vault(directory: dir, key: key).list().isEmpty)
    }

    func testDamagedFileIsNeverOverwritten() throws {
        try Data("{broken".utf8).write(to: file)
        XCTAssertThrowsError(try Vault(directory: dir, key: key))
        XCTAssertEqual(try Data(contentsOf: file), Data("{broken".utf8))
    }

    func testBackupMovesToAnotherMac() throws {
        let vault = try Vault(directory: dir, key: key)
        try vault.save(site: "example.com", username: "rat", password: secret)
        XCTAssertThrowsError(try Backup.export(vault, passphrase: "short", context: LAContext()))
        let data = try Backup.export(vault, passphrase: "a long made-up phrase", context: LAContext())
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("example.com"))
        let otherDir = dir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        let other = try Vault(directory: otherDir, key: SoftKey())
        XCTAssertThrowsError(try Backup.restore(data, passphrase: "the wrong phrase!!", into: other))
        XCTAssertEqual(try Backup.restore(data, passphrase: "a long made-up phrase", into: other).added, 1)
        XCTAssertEqual(try Backup.restore(data, passphrase: "a long made-up phrase", into: other).skipped, 1)
        XCTAssertEqual(try other.openPassword(id: other.list()[0].id, context: LAContext()).password, secret)
    }

    func testRealKeyRefusesWithoutApproval() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let vault = try Vault.openOnThisMac(directory: dir)
        let login = try vault.save(site: "example.com", username: "rat", password: secret)
        let context = LAContext()
        context.interactionNotAllowed = true
        XCTAssertThrowsError(try vault.openPassword(id: login.id, context: context))
        try FileManager.default.removeItem(at: dir.appendingPathComponent("key.bin"))
        XCTAssertThrowsError(try Vault.openOnThisMac(directory: dir)) { XCTAssertEqual($0 as? PassRatError, .keyMissing) }
    }

    func testLoginsWithoutAWebsite() throws {
        let vault = try Vault(directory: dir, key: key)
        let wifi = try vault.save(site: Origin.named(" Home Wi-Fi ")!, username: "", password: "made-up")
        XCTAssertEqual([wifi.site, wifi.title], ["name:Home Wi-Fi", "Home Wi-Fi"]); XCTAssertFalse(wifi.hasSite)
        let again = try Vault(directory: dir, key: key)
        XCTAssertEqual(again.list().map(\.title), ["Home Wi-Fi"])
        XCTAssertEqual(try again.openPassword(id: wifi.id, context: LAContext()).password, "made-up")
        // Saving again replaces it, and a site with the same word is another login.
        try again.save(site: "name:Home Wi-Fi", username: "", password: "new one")
        try again.save(site: "home", username: "", password: "x")
        XCTAssertEqual(again.list().map(\.site), ["https://home", "name:Home Wi-Fi"])
        XCTAssertEqual(Origin.named("a/b"), "name:a-b")
        for bad in ["", "  ", "a\nb", String(repeating: "a", count: 61)] {
            XCTAssertNil(Origin.named(bad)); XCTAssertThrowsError(try vault.save(site: "name:" + bad, username: "", password: "x"))
        }
        // Nothing a browser reports can look like a name.
        for page in ["name:Home Wi-Fi", "name:Router", "https://name:Router"] { XCTAssertNil(Origin.ofPage(page)); XCTAssertNil(Origin.normalize(page)) }
    }

    func testCopyLoginsIntoAProject() throws {
        let vault = try Vault(directory: dir, key: key), context = LAContext()
        let project = try vault.addProject(name: "Backend").id
        let mail = try vault.save(site: "https://www.mail-box.example", username: "rat", password: "one")
        let other = try vault.save(site: "https://mail-box.example", username: "", password: "two")
        let wifi = try vault.save(site: "name:4 Café Wi-Fi", username: "", password: "three")
        let names = Pick.names([mail, other, wifi], taken: ["MAIL_BOX_EXAMPLE_PASSWORD"])
        XCTAssertEqual([mail, other, wifi].map { names[$0.id] }, ["MAIL_BOX_EXAMPLE_2_PASSWORD", "MAIL_BOX_EXAMPLE_3_PASSWORD", "_4_CAFE_WI_FI_PASSWORD"])
        XCTAssertTrue(names.values.allSatisfy(Secret.isName))

        func values() throws -> [String: String] { try vault.openSecrets(ids: vault.secrets(project: project, environment: "dev").map(\.id), context: context) }
        try vault.copyLogins([Pick(id: mail.id, name: "MAIL_PASSWORD"), Pick(id: other.id, name: "OTHER")], usernames: true, project: project, environment: "dev", context: context)
        XCTAssertEqual(try values(), ["MAIL_PASSWORD": "one", "MAIL_USERNAME": "rat", "OTHER": "two"])
        let kept = vault.secrets(project: project, environment: "dev"), first = kept[0], second = kept[1]
        XCTAssertEqual(try vault.open(first, context: context), try values()[first.name])
        // The id decides what is opened, and a name that doesn't belong to it gives nothing.
        let mixed = Secret(id: first.id, project: project, environment: "dev", name: second.name, savedOn: "", savedAt: Date(), ready: true, twoVersions: false, exposed: false)
        XCTAssertThrowsError(try vault.open(mixed, context: context)) { XCTAssertEqual($0 as? PassRatError, .secretNotFound) }
        // A name that is there, or used twice, changes nothing.
        for bad in [[Pick(id: wifi.id, name: "WIFI"), Pick(id: other.id, name: "MAIL_USERNAME")], [Pick(id: wifi.id, name: "A"), Pick(id: other.id, name: "A")]] {
            XCTAssertThrowsError(try vault.copyLogins(bad, usernames: true, project: project, environment: "dev", context: context)) { XCTAssertEqual($0 as? PassRatError, .secretExists) }
        }
        // It is a copy: the login stays, and changing it leaves the project alone.
        try vault.save(site: mail.site, username: "rat", password: "changed")
        XCTAssertEqual(try values()["MAIL_PASSWORD"], "one"); XCTAssertEqual(try values().count, 3); XCTAssertEqual(vault.list().count, 3)
    }
}
