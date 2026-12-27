import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

final class PasskeyTests: XCTestCase {
    var root: URL!
    let bucket = MemoryStore(), ok = LAContext(), place = R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!
    let page = "https://login.example.com", make = PasskeyAsk(site: "example.com", challenge: "bWFkZS11cC1jaGFsbGVuZ2U", account: "cmF0LTE", username: "rat")

    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func open(_ name: String, _ key: SoftKey = SoftKey()) throws -> Vault {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try Vault(directory: dir, key: key, name: name)
    }

    func check(_ answer: PasskeyAnswer, _ made: PasskeyAnswer, file: StaticString = #filePath, line: UInt = #line) throws {
        let key = try P256.Signing.PublicKey(derRepresentation: XCTUnwrap(Data(base64URL: XCTUnwrap(made.publicKey))))
        let signed = try XCTUnwrap(Data(base64URL: answer.authenticatorData)) + Data(SHA256.hash(data: XCTUnwrap(Data(base64URL: answer.clientData))))
        XCTAssertTrue(key.isValidSignature(try .init(derRepresentation: XCTUnwrap(Data(base64URL: XCTUnwrap(answer.signature)))), for: signed), file: file, line: line)
    }

    func testMakeAndUse() throws {
        let key = SoftKey(), vault = try open("Pro", key), made = try vault.makePasskey(make, page: page)
        let ask = PasskeyAsk(site: "example.com", challenge: "YW5vdGhlcg"), id = vault.passkeys[0].id
        let used = try vault.usePasskey(id: id, ask, page: page, context: ok)
        try check(used, made); XCTAssertEqual(used.account, make.account); XCTAssertEqual(used.credential, made.credential)
        XCTAssertEqual(String(decoding: Data(base64URL: used.clientData)!, as: UTF8.self), #"{"type":"webauthn.get","challenge":"YW5vdGhlcg","origin":"https://login.example.com","crossOrigin":false}"#)
        // For a check by a WebAuthn library that isn't ours, see Tests/passkeys/verify.mjs.
        if let path = ProcessInfo.processInfo.environment["PASSRAT_PASSKEY_OUT"] {
            try JSONEncoder().encode(["made": made, "used": used]).write(to: URL(fileURLWithPath: path))
        }
        // It stays after a restart, and the file doesn't show the private key.
        XCTAssertEqual(try open("Pro", key).passkeys, vault.passkeys)
        let raw = try vault.openPasskeys(context: ok)[0].key
        XCTAssertFalse(String(decoding: try Data(contentsOf: root.appendingPathComponent("Pro/vault.json")), as: UTF8.self).replacingOccurrences(of: "\\/", with: "/").contains(raw))
        // Only the ones the site names, and only there.
        XCTAssertEqual(vault.passkeys(for: PasskeyAsk(site: "example.com", challenge: "AA", credentials: ["AAAA"]), page: page), [])
        for (site, page) in [("example.com", "https://example.com.evil.test"), ("example.com", "https://notexample.com"), ("example.com", "http://example.com"), ("com", "https://example.com"), ("login.example.com", "https://example.com"), ("1.1", "https://1.1.1.1")] {
            XCTAssertThrowsError(try vault.usePasskey(id: id, PasskeyAsk(site: site, challenge: "AAAA"), page: page, context: ok), "\(site) \(page)")
            XCTAssertThrowsError(try vault.makePasskey(PasskeyAsk(site: site, challenge: "AAAA", account: "AAAA", username: "x"), page: page), "\(site) \(page)")
        }
        XCTAssertThrowsError(try vault.makePasskey(PasskeyAsk(site: "example.com", challenge: "\",\"a\":\"", account: "AAAA"), page: page))
        // A second one for the same account keeps the first.
        _ = try vault.makePasskey(make, page: page); XCTAssertEqual(vault.passkeys.count, 2)
        try vault.deletePasskey(id: id); XCTAssertEqual(vault.passkeys.count, 1)
        try vault.deletePasskey(id: vault.passkeys[0].id); XCTAssertNil(vault.contents.passkeys)
    }

    func testOnlyDomainsWithOneOwner() {
        for (site, page) in [("example.com", "https://a.example.com"), ("bbc.co.uk", "https://www.bbc.co.uk"), ("me.github.io", "https://a.me.github.io"),
                             ("me.github.io", "https://me.github.io"), ("localhost", "http://localhost:3000")] { XCTAssertTrue(WebAuthn.mayUse(site, page: page), "\(site) \(page)") }
        for (site, page) in [("github.io", "https://me.github.io"), ("co.uk", "https://bbc.co.uk"), ("workers.dev", "https://a.b.workers.dev"), ("vercel.app", "https://a.vercel.app"),
                             ("com", "https://example.com"), ("example.com", "https://notexample.com")] { XCTAssertFalse(WebAuthn.mayUse(site, page: page), "\(site) \(page)") }
    }

    func testOwnMacsGetThemAndSerialKeysDont() throws {
        func mac(_ name: String) throws -> (vault: Vault, sharing: Sharing) {
            let vault = try open(name), sharing = Sharing(vault: vault, directory: root.appendingPathComponent(name), syncKey: P256.KeyAgreement.PrivateKey()) { _ in self.bucket }
            _ = try sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
            return (vault, sharing)
        }
        let pro = try mac("Pro"), made = try pro.vault.makePasskey(make, page: page), air = try mac("Air")
        func settle() { for _ in 0..<4 { pro.sharing.sync(); air.sharing.sync() } }
        settle()
        try pro.sharing.approve(XCTUnwrap(pro.sharing.state.found.first), context: ok); try air.sharing.approve(XCTUnwrap(air.sharing.state.found.first), context: ok); settle()
        // From before the Macs were linked, and one after.
        let later = try pro.vault.makePasskey(make, page: page); settle()
        XCTAssertEqual(air.vault.passkeys.count, 2)
        let ask = PasskeyAsk(site: "example.com", challenge: "AAAA")
        for passkey in air.vault.passkeys(for: ask, page: page) {
            let used = try air.vault.usePasskey(id: passkey.id, ask, page: page, context: ok)
            try check(used, used.credential == made.credential ? made : later)
        }
        let device = P256.KeyAgreement.PrivateKey().publicKey.x963Representation, id = UUID().uuidString.lowercased()
        try pro.vault.setPerson(id: id, name: "iPhone", publicKey: device, syncKey: device, shared: [Sharing.logins], edits: false, context: ok)
        XCTAssertNil(pro.vault.content(for: pro.vault.people[0], from: pro.vault.shared, me: pro.vault.thisMac(syncKey: device)).passkeys)
        XCTAssertTrue(pro.vault.contents.allPasskeys.allSatisfy { $0.seals[id] == nil })
        try air.vault.deletePasskey(id: air.vault.passkeys[0].id); settle(); XCTAssertEqual(pro.vault.passkeys.count, 1)
    }

    func testBackup() throws {
        let vault = try open("Pro"), made = try vault.makePasskey(make, page: page), other = try open("New")
        let data = try Backup.export(vault, passphrase: "a long passphrase", context: ok)
        XCTAssertEqual(try Backup.restore(data, passphrase: "a long passphrase", into: other).added, 1)
        XCTAssertEqual(try Backup.restore(data, passphrase: "a long passphrase", into: other).skipped, 1)
        try check(other.usePasskey(id: other.passkeys[0].id, PasskeyAsk(site: "example.com", challenge: "AAAA"), page: page, context: ok), made)
    }
}
