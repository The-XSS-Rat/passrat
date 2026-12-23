import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

final class SharingTests: XCTestCase {
    struct TestMac { let vault: Vault; let sharing: Sharing; let key: SoftKey; let syncKey: P256.KeyAgreement.PrivateKey }
    var root: URL!
    var folder: URL { root.appendingPathComponent("cloud") }
    let ok = LAContext()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func mac(_ name: String, key: SoftKey = SoftKey(), syncKey: P256.KeyAgreement.PrivateKey = .init()) throws -> TestMac {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vault = try Vault(directory: dir, key: key, name: name)
        return TestMac(vault: vault, sharing: Sharing(vault: vault, directory: dir, syncKey: syncKey), key: key, syncKey: syncKey)
    }

    func passwords(_ mac: TestMac) throws -> [String] {
        try mac.vault.list().map { "\($0.site.dropFirst(8)) \($0.username) \(try mac.vault.openPassword(id: $0.id, context: ok).password)" }.sorted()
    }

    func settle(_ macs: TestMac...) { for _ in 0..<3 { macs.forEach { $0.sharing.sync() } } }

    /// One click on each Mac, the same number on both, one approval on each.
    func pair(_ a: TestMac, _ b: TestMac) throws {
        try a.sharing.share(in: folder)
        try b.sharing.share(in: folder)
        settle(a, b)
        let onA = a.sharing.state.found, onB = b.sharing.state.found
        XCTAssertEqual(onA.map(\.mac.name), ["Air"]); XCTAssertEqual(onB.map(\.mac.name), ["Pro"])
        XCTAssertEqual(onA.map(\.number), onB.map(\.number))
        try a.sharing.approve(onA[0], context: ok)
        XCTAssertEqual(a.sharing.state.waitingFor.map(\.name), ["Air"])
        XCTAssertTrue(a.sharing.state.found.isEmpty)
        try b.sharing.approve(onB[0], context: ok)
        settle(a, b)
        for m in [a, b] {
            XCTAssertEqual(m.sharing.state.sharedWith.count, 1)
            XCTAssertFalse(m.sharing.state.looking)
        }
        XCTAssertEqual(try files().filter { $0.hasSuffix("passrat-mac") }, [], "the cards are cleaned up")
    }

    func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }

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

    func testNothingOpensBeforeBothApprove() throws {
        let a = try mac("Pro"), b = try mac("Air")
        try a.vault.save(site: "pro.example", username: "rat", password: "made-up-1")
        try b.vault.save(site: "air.example", username: "rat", password: "made-up-2")
        try a.sharing.share(in: folder); try b.sharing.share(in: folder)
        settle(a, b)
        XCTAssertFalse(try files().contains { $0.hasSuffix("passrat-sync") }, "no logins go out before approval")
        try b.sharing.approve(b.sharing.state.found[0], context: ok)
        settle(a, b)
        XCTAssertEqual(a.vault.list().map(\.site), ["https://pro.example"], "a Mac that isn't approved here adds nothing")
        XCTAssertEqual(b.vault.list().map(\.site), ["https://air.example"])
    }

    func testFolderShowsNoLogins() throws {
        let a = try mac("Pro"), b = try mac("Air")
        try a.vault.save(site: "pro.example", username: "ratname", password: "made-up-1")
        try pair(a, b)
        XCTAssertEqual(try files().count, 2)
        for file in try files() {
            let raw = String(decoding: try Data(contentsOf: folder.appendingPathComponent(file)), as: UTF8.self)
            for word in ["example", "ratname", "made-up", "logins"] { XCTAssertFalse(raw.contains(word), word) }
        }
        try Data("junk".utf8).write(to: folder.appendingPathComponent("junk.passrat-sync"))
        try Data("junk".utf8).write(to: folder.appendingPathComponent("junk.passrat-mac"))
        settle(a, b)
        XCTAssertEqual(try passwords(b), ["pro.example ratname made-up-1"])
    }

    /// Someone who controls the folder and swaps every key for their own.
    func testSwappedKeysGiveDifferentNumbers() throws {
        func person(_ id: String) -> Mac {
            Mac(id: id, name: "Mac", publicKey: P256.KeyAgreement.PrivateKey().publicKey.x963Representation, syncKey: P256.KeyAgreement.PrivateKey().publicKey.x963Representation)
        }
        var same = 0
        for _ in 0..<50 {
            let a = Pairing(me: person("a")), b = Pairing(me: person("b")), fakeA = Pairing(me: person("a")), fakeB = Pairing(me: person("b"))
            for _ in 0..<4 { a.step([fakeB.card]); fakeB.step([a.card]); b.step([fakeA.card]); fakeA.step([b.card]) }
            XCTAssertEqual(a.matches.count, 1); XCTAssertEqual(b.matches.count, 1)
            if a.matches[0].number == b.matches[0].number { same += 1 }
        }
        XCTAssertEqual(same, 0)
        // Changing only what was revealed is refused outright.
        let a = Pairing(me: person("a")), b = Pairing(me: person("b")), other = Pairing(me: person("a"))
        a.step([b.card]); b.step([a.card]); a.step([b.card]); other.step([b.card])
        var forged = a.card
        let mine = forged.reveals["b"]!
        forged.reveals["b"] = Card.Values(publicKey: person("a").publicKey, syncKey: mine.syncKey, random: mine.random)
        b.step([forged]); XCTAssertTrue(b.matches.isEmpty)
        b.step([a.card]); XCTAssertEqual(b.matches.map(\.number), a.matches.map(\.number))
        // A second, different answer starts over with a new number instead of being tried.
        let old = a.matches[0].number
        let rival = Pairing(me: person("b")); rival.step([a.card]); a.step([rival.card])
        XCTAssertTrue(a.matches.isEmpty)
        for _ in 0..<3 { b.step([a.card]); a.step([b.card]) }
        XCTAssertEqual(a.matches.map(\.number), b.matches.map(\.number)); XCTAssertNotEqual(a.matches[0].number, old)
    }

    func testClickingAgainOrRestartingWhilePairing() throws {
        for restartPro in [true, false] {
            root = root.appendingPathComponent("\(restartPro)")
            var a = try mac("Pro"), b = try mac("Air")
            try a.sharing.share(in: folder); try b.sharing.share(in: folder)
            settle(a, b)
            if restartPro { a = try mac("Pro", key: a.key, syncKey: a.syncKey); XCTAssertFalse(a.sharing.state.isOn) } else { b = try mac("Air", key: b.key, syncKey: b.syncKey) }
            try pair(a, b)
        }
    }

    func testAnOldFileCannotBringBackAPassword() throws {
        let a = try mac("Pro"), b = try mac("Air")
        let old = try a.vault.save(site: "x.example", username: "rat", password: "old")
        try pair(a, b)
        let url = folder.appendingPathComponent(try files().first { $0.hasPrefix(a.vault.thisMac(syncKey: Data()).id) }!), before = try Data(contentsOf: url)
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
        a = try mac("Pro", key: a.key, syncKey: a.syncKey); b = try mac("Air", key: b.key, syncKey: b.syncKey)
        settle(a, b)
        XCTAssertTrue(a.sharing.state.isOn)
        try a.vault.save(site: "x.example", username: "rat", password: "one")
        settle(a, b)
        XCTAssertTrue(a.sharing.state.found.isEmpty)
        XCTAssertEqual(try passwords(b), ["x.example rat one"])
        try b.sharing.stop()
        XCTAssertFalse(b.sharing.state.isOn)
        XCTAssertEqual(try passwords(b), ["x.example rat one"], "stopping keeps the logins")
        try b.vault.save(site: "x.example", username: "rat", password: "only-air")
        settle(a, b)
        XCTAssertEqual(try passwords(a), ["x.example rat one"])
        XCTAssertEqual(a.sharing.state.waitingFor.map(\.name), ["Air"])
        // Sharing again picks up where they left off. The newer password replaces the one it was based on.
        try pair(a, b)
        XCTAssertEqual(try passwords(a), ["x.example rat only-air"])
        XCTAssertEqual(try passwords(b), ["x.example rat only-air"])
    }

    func testThirdMac() throws {
        let a = try mac("Pro"), b = try mac("Air"), c = try mac("Mini")
        try a.vault.save(site: "a.example", username: "rat", password: "1")
        try b.vault.save(site: "b.example", username: "rat", password: "2")
        try pair(a, b)
        for m in [a, b, c] { try m.sharing.share(in: folder) }
        settle(a, b, c)
        XCTAssertEqual(c.sharing.state.found.count, 2)
        for m in [a, b, c] { for found in m.sharing.state.found { try m.sharing.approve(found, context: ok) } }
        settle(a, b, c)
        for m in [a, b, c] {
            XCTAssertEqual(try passwords(m), ["a.example rat 1", "b.example rat 2"])
            XCTAssertEqual(m.sharing.state.sharedWith.count, 2)
        }
    }

    func testOpensAVaultFromBeforeSharing() throws {
        let key = SoftKey(), id = "0b5e", site = "https://old.example", user = "rat"
        var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: Scheme.suite, info: Scheme.info)
        let sealed = try sender.seal(Data("made-up-old".utf8), authenticating: SealedLogin(id: id, site: site, username: user, savedOn: "", savedAt: Date(), seals: [:]).binding)
        let json: [String: Any] = ["version": 1, "logins": [["id": id, "site": site, "username": user,
            "encapsulatedKey": sender.encapsulatedKey.base64EncodedString(), "ciphertext": sealed.base64EncodedString()]]]
        let dir = root.appendingPathComponent("Pro")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("vault.json"))
        for _ in 0..<2 { XCTAssertEqual(try passwords(try mac("Pro", key: key)), ["old.example rat made-up-old"]) }
        XCTAssertEqual(try mac("Pro", key: key).vault.thisMac(syncKey: Data()).id, try mac("Pro", key: key).vault.thisMac(syncKey: Data()).id)
    }
}
