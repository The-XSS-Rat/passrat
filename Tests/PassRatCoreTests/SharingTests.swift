import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

final class SharingTests: XCTestCase {
    struct TestMac { let vault: Vault; let sharing: Sharing; let key: SoftKey; let dir: URL }
    var root: URL!
    var folder: URL { root.appendingPathComponent("cloud") }
    let ok = LAContext()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func mac(_ name: String, key: SoftKey = SoftKey()) throws -> TestMac {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vault = try Vault(directory: dir, key: key, name: name)
        return TestMac(vault: vault, sharing: try Sharing(vault: vault, directory: dir), key: key, dir: dir)
    }

    func passwords(_ mac: TestMac) throws -> [String] {
        try mac.vault.list().map { "\($0.site.dropFirst(8)) \($0.username) \(try mac.vault.openPassword(id: $0.id, context: ok).password)" }.sorted()
    }

    func settle(_ macs: TestMac...) { for _ in 0..<3 { macs.forEach { $0.sharing.sync() } } }

    func pair(_ a: TestMac, _ b: TestMac) throws {
        let code = try a.sharing.start(in: folder)
        try b.sharing.join(code.lowercased().replacingOccurrences(of: "-", with: " "), in: folder, context: ok)
        a.sharing.sync()
        XCTAssertEqual(a.sharing.state.pending.map(\.name), ["Air"])
        try a.sharing.approve(a.sharing.state.pending[0], context: ok)
        settle(b, a)
    }

    func testJoiningKeepsEverythingFromBothMacs() throws {
        let a = try mac("Pro"), b = try mac("Air")
        try a.vault.save(site: "pro.example", username: "rat", password: "made-up-1")
        try b.vault.save(site: "air.example", username: "rat", password: "made-up-2")
        for m in [a, b] { try m.vault.save(site: "both.example", username: "same", password: "equal") }
        try a.vault.save(site: "both.example", username: "differs", password: "from-pro")
        try b.vault.save(site: "both.example", username: "differs", password: "from-air")
        try pair(a, b)
        let all = ["air.example rat made-up-2", "both.example differs from-air", "both.example differs from-pro", "both.example same equal", "pro.example rat made-up-1"]
        XCTAssertEqual(try passwords(a), all)
        XCTAssertEqual(try passwords(b), all)
        let versions = a.vault.list().filter { $0.version != nil }
        XCTAssertEqual(versions.map(\.username), ["differs", "differs"])
        XCTAssertTrue(versions.contains { $0.version!.contains("Air") } && versions.contains { $0.version!.contains("Pro") })
        XCTAssertThrowsError(try Backup.export(a.vault, passphrase: "a long made-up phrase", context: ok)) { XCTAssertEqual($0 as? PassRatError, .twoVersions) }
        // Choosing one settles it on both.
        let pick = try b.vault.list().first { try $0.username == "differs" && b.vault.openPassword(id: $0.id, context: ok).password == "from-air" }!
        try b.vault.keep(id: pick.id, context: ok)
        settle(b, a)
        XCTAssertEqual(try passwords(a).filter { $0.contains("differs") }, ["both.example differs from-air"])
        XCTAssertEqual(try passwords(a), try passwords(b))
    }

    func testEditsWhileApart() throws {
        let a = try mac("Pro"), b = try mac("Air")
        for name in ["edited", "clash", "deleted", "deleted-and-edited"] { try a.vault.save(site: "x.example", username: name, password: "old") }
        try pair(a, b)
        let opens = a.key.opens + b.key.opens
        func id(_ m: TestMac, _ name: String) -> String { m.vault.list().first { $0.username == name }!.id }
        try a.vault.save(site: "x.example", username: "edited", password: "new")
        try a.vault.save(site: "x.example", username: "clash", password: "pro")
        try b.vault.save(site: "x.example", username: "clash", password: "air")
        try b.vault.delete(id: id(b, "deleted"))
        try b.vault.delete(id: id(b, "deleted-and-edited"))
        try a.vault.save(site: "x.example", username: "deleted-and-edited", password: "kept")
        settle(a, b)
        XCTAssertEqual(a.key.opens + b.key.opens, opens, "syncing must never open a password")
        let all = ["x.example clash air", "x.example clash pro", "x.example deleted-and-edited kept", "x.example edited new"]
        XCTAssertEqual(try passwords(a), all)
        XCTAssertEqual(try passwords(b), all)
        // Each Mac picks a different one: both come back, neither is lost.
        for (m, want) in [(a, "pro"), (b, "air")] {
            let pick = try m.vault.list().first { try $0.username == "clash" && m.vault.openPassword(id: $0.id, context: ok).password == want }!
            try m.vault.keep(id: pick.id, context: ok)
        }
        settle(a, b)
        XCTAssertEqual(try passwords(b), all)
    }

    func testNothingOpensBeforeApproval() throws {
        let a = try mac("Pro"), b = try mac("Air")
        try a.vault.save(site: "pro.example", username: "rat", password: "made-up-1")
        try b.vault.save(site: "air.example", username: "rat", password: "made-up-2")
        let code = try a.sharing.start(in: folder)
        try b.sharing.join(code, in: folder, context: ok)
        settle(a, b)
        XCTAssertEqual(a.vault.list().map(\.site), ["https://pro.example"], "an unapproved Mac must not add logins")
        let waiting = b.vault.list().first { $0.site == "https://pro.example" }!
        XCTAssertFalse(waiting.ready)
        XCTAssertThrowsError(try b.vault.openPassword(id: waiting.id, context: ok)) { XCTAssertEqual($0 as? PassRatError, .notReady) }
    }

    func testFolderShowsNothingAndIgnoresStrangers() throws {
        let a = try mac("Pro"), b = try mac("Air"), c = try mac("Stranger")
        try a.vault.save(site: "pro.example", username: "ratname", password: "made-up-1")
        try pair(a, b)
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let raw = String(decoding: try Data(contentsOf: file), as: UTF8.self)
            for word in ["example", "ratname", "made-up", "Pro", "logins"] { XCTAssertFalse(raw.contains(word), word) }
        }
        let wrong = Sharing.text(Data(repeating: 7, count: 15))
        XCTAssertThrowsError(try c.sharing.join(wrong, in: folder, context: ok)) { XCTAssertEqual($0 as? PassRatError, .noSharedVault) }
        XCTAssertThrowsError(try c.sharing.join("too short", in: folder, context: ok)) { XCTAssertEqual($0 as? PassRatError, .badCode) }
        XCTAssertFalse(c.sharing.state.isOn)
        // A damaged file, a file of another vault and a file renamed to another Mac change nothing.
        let mine = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)[0]
        try FileManager.default.copyItem(at: mine, to: folder.appendingPathComponent("renamed.passrat-vault"))
        try Data("junk".utf8).write(to: folder.appendingPathComponent("junk.passrat-vault"))
        _ = try c.sharing.start(in: folder)
        settle(a, b)
        XCTAssertTrue(a.sharing.state.pending.isEmpty && b.sharing.state.pending.isEmpty)
        XCTAssertEqual(try passwords(a), ["pro.example ratname made-up-1"])
    }

    func testAnOldFileCannotBringBackAPassword() throws {
        let a = try mac("Pro"), b = try mac("Air")
        let old = try a.vault.save(site: "x.example", username: "rat", password: "old")
        try pair(a, b)
        let url = folder.appendingPathComponent("\(a.vault.shared.mac.id).passrat-vault"), before = try Data(contentsOf: url)
        try a.vault.save(site: "x.example", username: "rat", password: "new")
        settle(a, b)
        try before.write(to: url)
        b.sharing.sync()
        XCTAssertNil(b.vault.login(id: old.id))
        XCTAssertEqual(try passwords(b), ["x.example rat new"])
    }

    func testSurvivesRestartAndStop() throws {
        var a = try mac("Pro"), b = try mac("Air")
        try pair(a, b)
        a = try mac("Pro", key: a.key); b = try mac("Air", key: b.key)
        XCTAssertTrue(a.sharing.state.isOn)
        try a.vault.save(site: "x.example", username: "rat", password: "one")
        settle(a, b)
        XCTAssertTrue(a.sharing.state.pending.isEmpty)
        XCTAssertEqual(try passwords(b), ["x.example rat one"])
        try b.sharing.stop()
        XCTAssertFalse(b.sharing.state.isOn)
        XCTAssertEqual(try passwords(b), ["x.example rat one"], "stopping keeps the logins")
        try b.vault.save(site: "x.example", username: "rat", password: "only-air")
        settle(a, b)
        XCTAssertEqual(try passwords(a), ["x.example rat one"])
    }

    func testThirdMacAndCodes() throws {
        let a = try mac("Pro"), b = try mac("Air"), c = try mac("Mini")
        try a.vault.save(site: "a.example", username: "rat", password: "1")
        try b.vault.save(site: "b.example", username: "rat", password: "2")
        try pair(a, b)
        try c.sharing.join(a.sharing.state.code!, in: folder, context: ok)
        settle(a, b)
        try a.sharing.approve(a.sharing.state.pending[0], context: ok)
        settle(a, b, c)
        XCTAssertEqual(try passwords(c), ["a.example rat 1", "b.example rat 2"])
        for _ in 0..<200 {
            let code = Data((0..<15).map { _ in UInt8.random(in: 0...255) })
            XCTAssertEqual(Sharing.bytes(Sharing.text(code)), code)
        }
    }

    func testOpensAVaultFromBeforeSharing() throws {
        let key = SoftKey(), id = "0b5e", site = "https://old.example", user = "rat"
        var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: Scheme.suite, info: Scheme.info)
        let sealed = try sender.seal(Data("made-up-old".utf8), authenticating: SealedLogin.binding(id: id, site: site, username: user))
        let json: [String: Any] = ["version": 1, "logins": [["id": id, "site": site, "username": user,
            "encapsulatedKey": sender.encapsulatedKey.base64EncodedString(), "ciphertext": sealed.base64EncodedString()]]]
        let dir = root.appendingPathComponent("Pro")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("vault.json"))
        for _ in 0..<2 { XCTAssertEqual(try passwords(try mac("Pro", key: key)), ["old.example rat made-up-old"]) }
        XCTAssertEqual(try mac("Pro", key: key).vault.shared.mac.id, try mac("Pro", key: key).vault.shared.mac.id)
    }
}
