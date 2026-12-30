import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// Every key here is made up or from the examples in RFC 6238.
final class CodeTests: XCTestCase {
    var root: URL!
    let bucket = MemoryStore(), ok = LAContext(), place = R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!

    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func open(_ name: String, _ key: SoftKey = SoftKey()) throws -> Vault {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try Vault(directory: dir, key: key, name: name)
    }
    func made(_ issuer: String, _ account: String, _ secret: String = "made-up-NOTREAL-key") -> CodeKey { CodeKey(issuer: issuer, account: account, secret: Data(secret.utf8))! }

    // MARK: Google Authenticator's export, built by hand

    func number(_ value: UInt64) -> Data {
        var value = value, out = Data()
        repeat { out.append(UInt8(value & 0x7F) | (value > 0x7F ? 0x80 : 0)); value >>= 7 } while value > 0
        return out
    }
    func field(_ id: UInt64, _ value: UInt64) -> Data { number(id << 3) + number(value) }
    @nonobjc func field(_ id: UInt64, _ data: Data) -> Data { number(id << 3 | 2) + number(UInt64(data.count)) + data }
    func account(_ secret: String, _ name: String, _ issuer: String, algorithm: UInt64 = 1, digits: UInt64 = 1, type: UInt64 = 2) -> Data {
        field(1, field(1, Data(secret.utf8)) + field(2, Data(name.utf8)) + field(3, Data(issuer.utf8)) + field(4, algorithm) + field(5, digits) + field(6, type))
    }
    func link(_ data: Data) -> String { "otpauth-migration://offline?data=" + data.base64EncodedString().addingPercentEncoding(withAllowedCharacters: .alphanumerics)! }

    func testCodesOfTheStandard() {
        let ascii = "1234567890"
        func key(_ count: Int, _ algorithm: CodeKey.Algorithm) -> CodeKey { CodeKey(issuer: "Test", account: "", secret: Data(String(String(repeating: ascii, count: 7).prefix(count)).utf8), algorithm: algorithm, digits: 8)! }
        for (time, one, two, three) in [(59.0, "94287082", "46119246", "90693936"), (1111111109, "07081804", "68084774", "25091201"), (1234567890, "89005924", "91819424", "93441116"), (20000000000, "65353130", "77737706", "47863826")] {
            let date = Date(timeIntervalSince1970: time)
            XCTAssertEqual(key(20, .sha1).code(at: date), one); XCTAssertEqual(key(32, .sha256).code(at: date), two); XCTAssertEqual(key(64, .sha512).code(at: date), three)
        }
        XCTAssertEqual(CodeKey(issuer: "Test", account: "", secret: Data("12345678901234567890".utf8))!.code(at: Date(timeIntervalSince1970: 1111111109)), "081804")
    }

    func testReadsOneAccount() throws {
        let scan = try XCTUnwrap(CodeScan("otpauth://totp/Shop:rat%40example.com?secret=gezd%20gnbv-GY3TQOJQ&issuer=Shop&digits=8&period=60&algorithm=sha256"))
        XCTAssertEqual(scan.keys, [CodeKey(issuer: "Shop", account: "rat@example.com", secret: Data("1234567890".utf8), algorithm: .sha256, digits: 8, period: 60)!])
        XCTAssertEqual(CodeScan("otpauth://totp/Shop:rat?secret=GEZDGNBV")?.keys.first?.issuer, "Shop")
        XCTAssertEqual(CodeScan("otpauth://totp/a:b?secret=GEZDGNBV&issuer=Shop")?.keys.first?.account, "a:b")
        XCTAssertEqual(CodeScan("otpauth://hotp/Shop:rat?secret=GEZDGNBV&counter=1")?.skipped, ["Shop:rat"])
        for bad in ["", "https://example.com", "otpauth://totp/x", "otpauth://totp/x?secret=", "otpauth://totp/x?secret=01890", "otpauth://totp/?secret=GEZDGNBV", "otpauth://totp/x?secret=GEZDGNBV&digits=5",
                    "otpauth://totp/x?secret=GEZDGNBV&digits=x", "otpauth://totp/x?secret=GEZDGNBV&period=0", "otpauth://totp/x?secret=GEZDGNBV&algorithm=MD5", "otpauth://steam/x?secret=GEZDGNBV",
                    "PR1-ABCDE-FGHJK-MNPQR-STVWX-YZ234-56789@passrat.example.workers.dev"] { XCTAssertNil(CodeScan(bad), bad) }
        XCTAssertNil(CodeScan("otpauth://totp/x?secret=GEZDGNBV&issuer=" + String(repeating: "a", count: 17_000)))
        XCTAssertEqual(CodeScan("otpauth://totp/x?secret=GEZDGNBV&issuer=First&issuer=Second")?.keys.first?.issuer, "First")
        XCTAssertEqual(CodeKey(name: "Bank", typed: " gezd gnbv ")?.issuer, "Bank"); XCTAssertNil(CodeKey(name: "Bank", typed: "not a key!")); XCTAssertNil(CodeKey(name: " ", typed: "GEZDGNBV"))
        XCTAssertEqual(made("Shop\u{202E}\n", "rat").issuer, "Shop")
    }

    func testReadsGoogleAuthenticator() throws {
        let all = account("key-one-made-up", "Shop:rat@example.com", "Shop") + account("key-two-made-up", "rat", "", algorithm: 3, digits: 2) + account("counts", "old", "Bank", type: 1) + account("x", "md5", "Bank", algorithm: 4)
        let scan = try XCTUnwrap(CodeScan(link(all + field(2, 1) + field(3, 2) + field(4, 1) + field(5, 77))))
        XCTAssertEqual(scan.keys, [CodeKey(issuer: "Shop", account: "rat@example.com", secret: Data("key-one-made-up".utf8))!, CodeKey(issuer: "", account: "rat", secret: Data("key-two-made-up".utf8), algorithm: .sha512, digits: 8)!])
        XCTAssertEqual(scan.skipped, ["Bank, old", "Bank, md5"]); XCTAssertEqual(scan.part, 1); XCTAssertEqual(scan.parts, 2); XCTAssertEqual(scan.batch, 77)
        // A batch id can be negative, which takes ten bytes.
        XCTAssertEqual(CodeScan(link(all + field(5, UInt64(bitPattern: -5))))?.batch, UInt64(bitPattern: -5))
        // Damaged ones are refused, cut off at any place, and never crash.
        for length in 0..<all.count { _ = CodeScan(link(all.prefix(length))) }
        for bad in [Data(), Data([0x0A]), Data([0x0A, 0xFF]), number(1 << 3 | 2) + number(.max), Data(repeating: 0xFF, count: 30), Data([0x0D, 1, 2, 3, 4]), all + field(3, 2) + field(4, 2), all + field(3, .max), all.dropLast(3), field(1, Data([0x08])), field(1, Data([0x0A, 9]))] { XCTAssertNil(CodeScan(link(bad))) }
        // Fields from a later version are left alone, and an account that can't be kept has a name to show.
        XCTAssertEqual(CodeScan(link(field(1, field(1, Data("made-up".utf8)) + field(2, Data("rat".utf8)) + field(9, 1))))?.keys.first?.account, "rat")
        XCTAssertEqual(CodeScan(link(field(1, field(6, 1))))?.skipped, ["An account without a name"])
        XCTAssertNil(CodeScan("otpauth-migration://offline")); XCTAssertNil(CodeScan("otpauth-migration://offline?data=%%%"))
    }

    func testSavesWithoutLeakingAndNeverReplaces() throws {
        let key = SoftKey(), vault = try open("Pro", key), at = Date(timeIntervalSince1970: 1_000_000_010)
        XCTAssertEqual(try vault.addCodes([made("Shop", "rat"), made("Shop", "rat"), made("Bank", "rat", "second-NOTREAL")], context: ok), 2)
        let raw = String(decoding: try Data(contentsOf: root.appendingPathComponent("Pro/vault.json")), as: UTF8.self)
        for text in ["NOTREAL", Data("made-up-NOTREAL-key".utf8).base64EncodedString()] { XCTAssertFalse(raw.contains(text)) }
        let again = try open("Pro", key), shop = try XCTUnwrap(again.codes.last)
        XCTAssertEqual(again.codes.map(\.title), ["Bank", "Shop"])
        let code = try again.code(id: shop.id, at: at, context: ok)
        XCTAssertEqual(code.now, made("Shop", "rat").code(at: at)); XCTAssertEqual(code.seconds, 10); XCTAssertEqual(code.next, made("Shop", "rat").code(at: at.addingTimeInterval(30)))
        // Another key under the same name is another account. The same key under another name isn't.
        XCTAssertEqual(try again.addCodes([made("Shop", "rat", "third-NOTREAL"), made("Renamed", "x")], context: ok), 1); XCTAssertEqual(again.codes.count, 3)
        // Editing the name in the file makes it impossible to open.
        let url = root.appendingPathComponent("Pro/vault.json"), text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        try Data(text.replacingOccurrences(of: "\"Bank\"", with: "\"Evil\"").utf8).write(to: url)
        let changed = try open("Pro", key); XCTAssertThrowsError(try changed.code(id: XCTUnwrap(changed.codes.first).id, context: ok))
        try again.deleteCode(id: shop.id); XCTAssertThrowsError(try again.code(id: shop.id, context: ok))
        for code in again.codes { try again.deleteCode(id: code.id) }; XCTAssertNil(again.contents.codes)
    }

    func testDamagedOnesAndMissingApproval() throws {
        final class Refusing: VaultKey {
            let key = SoftKey(); var refuses = false
            struct Cancelled: Error {}
            var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
            func open(encapsulatedKey: Data, ciphertext: Data, binding: Data, context: LAContext) throws -> Data {
                if refuses { throw Cancelled() }
                return try key.open(encapsulatedKey: encapsulatedKey, ciphertext: ciphertext, binding: binding, context: context)
            }
        }
        let dir = root.appendingPathComponent("Pro"), key = Refusing()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vault = try Vault(directory: dir, key: key, name: "Pro"); _ = try vault.addCodes([made("Shop", "rat")], context: ok)
        // An approval that ended has to come through as that, or the app doesn't ask again.
        key.refuses = true; XCTAssertThrowsError(try vault.code(id: vault.codes[0].id, context: ok)) { XCTAssertTrue($0 is Refusing.Cancelled) }
        key.refuses = false; XCTAssertEqual(try vault.code(id: vault.codes[0].id, context: ok).now.count, 6)
        // A name that can't be shown, such as from a changed backup, isn't saved.
        let odd = String(decoding: try JSONEncoder().encode(made("Shop", "rat", "other-NOTREAL")), as: UTF8.self).replacingOccurrences(of: "\"rat\"", with: "\"r\\u202Eat\"")
        XCTAssertEqual(try vault.addCodes([JSONDecoder().decode(CodeKey.self, from: Data(odd.utf8))], context: ok), 0)
        let item = SealedCode(id: "made-up", issuer: "Bank", account: "", savedOn: "Pro", savedAt: Date(), seals: [:]); XCTAssertEqual(item.scopes, [Sharing.codes])
        try vault.change { next in try vault.add([(item, "not a key")], to: &next, \.allCodes) }
        XCTAssertThrowsError(try vault.code(id: "made-up", context: ok)) { XCTAssertEqual($0 as? PassRatError, .badCode) }
        // One that waits for another Mac isn't left out of a backup without a word.
        try vault.deleteCode(id: "made-up"); try vault.change { $0.allCodes[0].seals = [:] }; XCTAssertFalse(vault.codes[0].ready)
        XCTAssertThrowsError(try Backup.export(vault, passphrase: "a long passphrase", context: ok)) { XCTAssertEqual($0 as? PassRatError, .notReady) }
    }

    func testBackup() throws {
        let vault = try open("Pro"), new = try open("New"), at = Date(timeIntervalSince1970: 1_000_000_000)
        _ = try vault.addCodes([made("Shop", "rat"), made("Shop", "rat", "other-NOTREAL")], context: ok)
        let data = try Backup.export(vault, passphrase: "a long passphrase", context: ok)
        XCTAssertEqual(try Backup.restore(data, passphrase: "a long passphrase", into: new).added, 2)
        XCTAssertEqual(Set(try new.codes.map { try new.code(id: $0.id, at: at, context: ok).now }), Set(try vault.codes.map { try vault.code(id: $0.id, at: at, context: ok).now }))
        let second = try Backup.restore(data, passphrase: "a long passphrase", into: new); XCTAssertEqual(second.added, 0); XCTAssertEqual(second.skipped, 2)
    }

    func testOwnMacsGetThemAndSerialKeysOnlyWhenShared() throws {
        func mac(_ name: String) throws -> (vault: Vault, sharing: Sharing) {
            let vault = try open(name), sharing = Sharing(vault: vault, directory: root.appendingPathComponent(name), syncKey: P256.KeyAgreement.PrivateKey()) { _ in self.bucket }
            _ = try sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
            return (vault, sharing)
        }
        let pro = try mac("Pro"), at = Date(timeIntervalSince1970: 1_000_000_000); _ = try pro.vault.addCodes([made("Shop", "rat")], context: ok)
        let air = try mac("Air")
        func settle() { for _ in 0..<4 { pro.sharing.sync(); air.sharing.sync() } }
        settle()
        try pro.sharing.approve(XCTUnwrap(pro.sharing.state.found.first), context: ok); try air.sharing.approve(XCTUnwrap(air.sharing.state.found.first), context: ok); settle()
        XCTAssertEqual(try air.vault.code(id: XCTUnwrap(air.vault.codes.first).id, at: at, context: ok).now, made("Shop", "rat").code(at: at))
        _ = try air.vault.addCodes([made("Bank", "rat", "second-NOTREAL")], context: ok); settle(); XCTAssertEqual(pro.vault.codes.map(\.ready), [true, true])
        try pro.vault.deleteCode(id: XCTUnwrap(pro.vault.codes.last).id); settle(); XCTAssertEqual(air.vault.codes.map(\.title), ["Bank"])
        let device = P256.KeyAgreement.PrivateKey().publicKey.x963Representation, id = UUID().uuidString.lowercased()
        try pro.vault.setPerson(id: id, name: "iPhone", publicKey: device, syncKey: device, shared: [Sharing.logins], edits: false, context: ok)
        XCTAssertNil(pro.vault.content(for: pro.vault.people[0], from: pro.vault.shared, me: pro.vault.thisMac(syncKey: device)).codes)
        XCTAssertTrue(pro.vault.contents.allCodes.allSatisfy { $0.seals[id] == nil })
        // Only once the owner picks them, also the ones that are added later, and taken away again.
        func given() throws -> Vault.Shared { pro.vault.content(for: try XCTUnwrap(pro.vault.people.first), from: pro.vault.shared, me: pro.vault.thisMac(syncKey: device)) }
        try pro.vault.setPerson(id: id, name: "iPhone", publicKey: device, syncKey: device, shared: [Sharing.codes], edits: false, context: ok)
        XCTAssertEqual(try given().codes?.map(\.issuer), ["Bank"]); XCTAssertEqual(try given().codes?.first?.seals.keys.sorted(), [id])
        _ = try pro.vault.addCodes([made("Later", "rat", "later-NOTREAL")], context: ok); XCTAssertEqual(try given().codes?.count, 2); XCTAssertEqual(pro.vault.waiting(for: pro.vault.people[0]), 0)
        try pro.vault.setPerson(id: id, name: "iPhone", publicKey: device, syncKey: device, shared: [Sharing.logins], edits: false, context: ok)
        XCTAssertNil(try given().codes); XCTAssertTrue(pro.vault.contents.allCodes.allSatisfy { $0.seals[id] == nil })
        try pro.vault.deleteCode(id: XCTUnwrap(pro.vault.codes.last).id); settle()
        try air.vault.forgetMacs(); XCTAssertEqual(air.vault.codes.count, 1); XCTAssertEqual(air.vault.contents.allCodes[0].seals.count, 1)
    }

    func testADeviceMakesTheCodesItGot() throws {
        let mac = try open("Mac"), key = SoftKey(), phone = try open("iPhone", key), at = Date(timeIntervalSince1970: 1_000_000_000), id = UUID().uuidString.lowercased(), theirs = key.publicKey.x963Representation
        _ = try mac.addCodes([made("Shop", "rat")], context: ok)
        try mac.setPerson(id: id, name: "iPhone", publicKey: theirs, syncKey: theirs, shared: [Sharing.codes], edits: true, context: ok)
        func send() throws { var file = mac.content(for: mac.people[0], from: mac.shared, me: mac.thisMac(syncKey: theirs)); file.at = Date(); XCTAssertTrue(try phone.receive(JSONDecoder().decode(Vault.Shared.self, from: JSONEncoder().encode(file)), as: id)) }
        try send()
        let code = try XCTUnwrap(phone.codes.first); XCTAssertTrue(code.received); XCTAssertTrue(code.ready); XCTAssertFalse(mac.codes[0].received)
        XCTAssertEqual(try phone.code(id: code.id, at: at, context: ok).now, made("Shop", "rat").code(at: at))
        // They stay the owner's: not deleted here, not sent on, and not in what this device calls its own.
        XCTAssertThrowsError(try phone.deleteCode(id: code.id)) { XCTAssertEqual($0 as? PassRatError, .fromElsewhere) }
        XCTAssertNil(phone.shared.codes); XCTAssertEqual(try phone.openCodes(context: ok), [])
        // Own ones sit next to them, and the ones that are taken back are gone.
        _ = try phone.addCodes([made("Own", "rat", "own-NOTREAL")], context: ok); XCTAssertEqual(phone.codes.map(\.received), [false, true])
        try mac.setPerson(id: id, name: "iPhone", publicKey: theirs, syncKey: theirs, shared: [Sharing.logins], edits: true, context: ok); try send()
        XCTAssertEqual(phone.codes.map(\.title), ["Own"]); XCTAssertNil(phone.contents.received?.codes)
    }
}
