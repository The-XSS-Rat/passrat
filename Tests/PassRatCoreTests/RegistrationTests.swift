import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

final class RegistrationTests: XCTestCase {
    var root: URL!
    let bucket = MemoryStore(), ok = LAContext(), place = R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!

    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func open(_ name: String, _ key: SoftKey = SoftKey()) throws -> Vault {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try Vault(directory: dir, key: key, name: name)
    }
    var made: Registration { var r = Registration(); r[.email] = " rat@example.com "; r[.givenName] = "Test"; r[.familyName] = "Rat"; r[.birthday] = "1990-12-31"; return r }

    func testOneLine() {
        for (text, name, place) in [("me@example.com github.com", "me@example.com", "https://github.com"), ("  me@example.com   https://github.com/login ", "me@example.com", "https://github.com"),
                                    ("rat github.com", "rat", "https://github.com"), ("me@example.com localhost:3000", "me@example.com", "https://localhost:3000"),
                                    ("me@example.com Home Wi-Fi", "me@example.com", "name:Home Wi-Fi")] {
            let line = Origin.line(text)
            XCTAssertEqual(line?.username, name, text); XCTAssertEqual(line?.place, place, text)
        }
        for text in ["", "github.com", "me@example.com", "me@example.com ", "Home Wi-Fi", "https://github.com me", "me@example.com http://github.com", "me@example.com other@github.com"] { XCTAssertNil(Origin.line(text), text) }
    }

    func testChecksWhatIsTyped() {
        XCTAssertNil(made.problem); XCTAssertEqual(made.tidy[.email], "rat@example.com"); XCTAssertEqual(made[.name], "Test Rat"); XCTAssertNil(Registration().problem)
        for (kind, value) in [(Registration.Kind.email, "rat@example"), (.email, "a b@example.com"), (.phone, "call me"), (.birthday, "31-12-1990"), (.birthday, "1990-02-30"), (.birthday, "2990-01-01"), (.city, "a\u{202E}b")] {
            var r = made; r[kind] = value; XCTAssertNotNil(r.problem, value); XCTAssertThrowsError(try open("Bad").saveRegistration(r))
        }
    }

    func testSealed() throws {
        let key = SoftKey(), vault = try open("Pro", key)
        XCTAssertTrue(try vault.openRegistration(context: ok).isEmpty); XCTAssertFalse(vault.hasRegistration)
        try vault.saveRegistration(made)
        XCTAssertEqual(try open("Pro", key).openRegistration(context: ok), made.tidy)
        XCTAssertFalse(String(decoding: try Data(contentsOf: root.appendingPathComponent("Pro/vault.json")), as: UTF8.self).contains("example.com"))
        var other = made; other[.city] = "Testville"; try vault.saveRegistration(other)
        XCTAssertEqual(vault.contents.allRegistrations.count, 1); XCTAssertEqual(try vault.openRegistration(context: ok)[.city], "Testville")
        // A backup has it, and doesn't replace what is there.
        let data = try Backup.export(vault, passphrase: "a long passphrase", context: ok), new = try open("New")
        XCTAssertEqual(try Backup.restore(data, passphrase: "a long passphrase", into: new).added, 1); XCTAssertEqual(try new.openRegistration(context: ok), other.tidy)
        XCTAssertEqual(try Backup.restore(data, passphrase: "a long passphrase", into: new).skipped, 1)
        try vault.saveRegistration(Registration()); XCTAssertNil(vault.contents.registrations)
    }

    func testOwnMacsGetItAndSerialKeysDont() throws {
        func mac(_ name: String) throws -> (vault: Vault, sharing: Sharing) {
            let vault = try open(name), sharing = Sharing(vault: vault, directory: root.appendingPathComponent(name), syncKey: P256.KeyAgreement.PrivateKey()) { _ in self.bucket }
            _ = try sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
            return (vault, sharing)
        }
        let pro = try mac("Pro"); try pro.vault.saveRegistration(made)
        let air = try mac("Air")
        func settle() { for _ in 0..<4 { pro.sharing.sync(); air.sharing.sync() } }
        settle()
        try pro.sharing.approve(XCTUnwrap(pro.sharing.state.found.first), context: ok); try air.sharing.approve(XCTUnwrap(air.sharing.state.found.first), context: ok); settle()
        XCTAssertEqual(try air.vault.openRegistration(context: ok), made.tidy)
        var other = made; other[.city] = "Testville"; try air.vault.saveRegistration(other); settle()
        XCTAssertEqual(try pro.vault.openRegistration(context: ok)[.city], "Testville")
        let device = P256.KeyAgreement.PrivateKey().publicKey.x963Representation, id = UUID().uuidString.lowercased()
        try pro.vault.setPerson(id: id, name: "iPhone", publicKey: device, syncKey: device, shared: [Sharing.logins], edits: false, context: ok)
        XCTAssertNil(pro.vault.content(for: pro.vault.people[0], from: pro.vault.shared, me: pro.vault.thisMac(syncKey: device)).registrations)
        XCTAssertTrue(pro.vault.contents.allRegistrations.allSatisfy { $0.seals[id] == nil })
    }

    func testNewPasswordKeepsTheOld() throws {
        let vault = try open("Pro"), login = try vault.save(site: "https://shop.example", username: "rat", password: "first")
        let new = try vault.replacePassword(id: login.id, with: "second", context: ok)
        XCTAssertEqual(new.site, "https://shop.example"); XCTAssertEqual(try vault.openPassword(id: new.id, context: ok).password, "second")
        let old = try XCTUnwrap(vault.list().first { !$0.hasSite })
        XCTAssertEqual(old.title, "Old password, shop.example"); XCTAssertEqual(old.username, "rat"); XCTAssertEqual(try vault.openPassword(id: old.id, context: ok).password, "first")
        // Only the last one, and the login itself is still one.
        _ = try vault.replacePassword(id: new.id, with: "third", context: ok)
        XCTAssertEqual(vault.list().count, 2); XCTAssertEqual(try vault.openPassword(id: XCTUnwrap(vault.list().first { !$0.hasSite }).id, context: ok).password, "second")
        XCTAssertThrowsError(try vault.replacePassword(id: login.id, with: "x", context: ok))
        let long = try vault.save(site: "https://" + String(repeating: "a", count: 60) + ".example", username: "", password: "p"); XCTAssertNoThrow(try vault.replacePassword(id: long.id, with: "q", context: ok))
        try vault.save(site: "https://bank.example", username: "rat", password: "p")
        XCTAssertEqual(vault.replaceable(on: "https://shop.example").map(\.site).prefix(2), ["https://shop.example", "https://" + String(repeating: "a", count: 60) + ".example"])
        XCTAssertEqual(vault.replaceable(on: "https://shop.example").count, 3)
    }
}
