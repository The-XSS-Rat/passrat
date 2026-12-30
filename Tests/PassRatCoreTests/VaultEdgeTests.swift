import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// Like `SoftKey`, with something that happens while the person is approving.
final class BusyKey: VaultKey {
    let key = SoftKey()
    var during: (() throws -> Void)?
    var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
    func open(encapsulatedKey: Data, ciphertext: Data, binding: Data, context: LAContext) throws -> Data {
        let work = during; during = nil
        try work?()
        return try key.open(encapsulatedKey: encapsulatedKey, ciphertext: ciphertext, binding: binding, context: context)
    }
}

/// Things in the vault that aren't there, aren't ready, or change halfway.
final class VaultEdgeTests: XCTestCase {
    var root: URL!
    let ok = LAContext(), key = BusyKey(), phrase = "a long made-up phrase"
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func open(_ name: String = "Pro") throws -> Vault {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try Vault(directory: dir, key: key, name: name)
    }
    func expect<T>(_ problem: PassRatError, _ work: @autoclosure () throws -> T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try work(), file: file, line: line) { XCTAssertEqual($0 as? PassRatError, problem, file: file, line: line) }
    }
    private func otherMac() -> Mac { let key = SoftKey().publicKey.x963Representation; return Mac(id: UUID().uuidString.lowercased(), name: "Air", publicKey: key, syncKey: key) }
    private func newID() -> String { UUID().uuidString.lowercased() }
    /// What another device shares, sealed for this vault.
    private func receive(_ vault: Vault, logins: [String] = [], projects: [Project] = [], secrets: [(String, String)] = [], edits: Edits? = nil, owners: [Owner]? = nil) throws {
        let device = newID()
        func seal<T: Sealed>(_ item: T) throws -> T { var item = item; item.seals[device] = try Vault.seal("theirs", item, key.publicKey); return item }
        XCTAssertTrue(try vault.receive(Vault.Shared(logins: logins.map { try seal(SealedLogin(id: newID(), site: $0, username: "rat", savedOn: "Theirs", savedAt: Date(), seals: [:])) }, retired: [], projects: projects,
            secrets: secrets.map { try seal(SealedSecret(id: newID(), project: $0.0, environment: "dev", name: $0.1, savedOn: "Theirs", savedAt: Date(), seals: [:])) }, kind: "member", format: 1, owners: owners, edits: edits, at: Date()), as: device))
    }

    // MARK: Not there

    func testWhatIsNotThere() throws {
        let vault = try open(), project = try vault.addProject(name: "Shop")
        expect(.notFound, try vault.saveSecrets([.init(name: "A", value: "1")], project: "none", environment: "dev"))
        expect(.notFound, try vault.editProject(id: "none", name: "New", environments: ["dev"]))
        expect(.badProjectName, try vault.addProject(name: " "))
        for bad in [[], ["dev", "dev"], ["a b"], (0...50).map { "e\($0)" }] { expect(.badEnvironment, try vault.addProject(name: "New", environments: bad)) }
        expect(.badEnvironment, try vault.saveSecrets([], project: project.id, environment: "a b"))
        expect(.badEnvironment, try vault.addWanted(["A"], project: project.id, environment: "a b", source: "rat/shop"))
        expect(.badSecretName, try vault.addWanted(["1A"], project: project.id, environment: "dev", source: "rat/shop")); expect(.badSecretName, try vault.addWanted(["A"], project: project.id, environment: "dev", source: "a\nb"))
        expect(.secretNotFound, try vault.openSecrets(ids: ["none"], context: ok)); expect(.secretNotFound, try vault.keepSecret(id: "none", context: ok)); expect(.notFound, try vault.openFile(id: "none", context: ok))
        XCTAssertEqual(vault.projects.map(\.name), ["Shop"])
        try vault.saveSecrets([.init(name: "A", value: "1")], project: project.id, environment: "dev")
        XCTAssertEqual(vault.secrets(project: project.id)[0].scope, "\(project.id)/dev/A")
    }

    func testWhatIsNotReady() throws {
        let vault = try open(), login = try vault.save(site: "one.example", username: "rat", password: "1"), project = try vault.addProject(name: "Shop")
        try vault.saveSecrets([.init(name: "A", value: "1")], project: project.id, environment: "dev"); try vault.addFile(Data("x".utf8), name: "x.txt", project: project.id)
        let good = vault.contents
        func export() throws -> Data { try Backup.export(vault, passphrase: phrase, context: ok) }
        // Another Mac saved them and hasn't sealed them for this one yet.
        try vault.change { $0.logins[0].seals = [:] }; expect(.notReady, try export()); expect(.notReady, try vault.openPassword(id: login.id, context: ok))
        try vault.change { $0 = good; $0.secrets[0].seals = [:] }; expect(.notReady, try export())
        try vault.change { $0 = good; $0.files[0].seals = [:] }; expect(.notReady, try export())
        // Two Macs saved the same one.
        try vault.change { next in next = good; let old = good.secrets[0]; next.secrets.append(SealedSecret(id: self.newID(), project: old.project, environment: old.environment, name: old.name, savedOn: "Air", savedAt: Date(), seals: old.seals)) }
        expect(.twoVersions, try export())
        try vault.change { next in next = good; let old = good.files[0]; next.files.append(SealedFile(id: self.newID(), project: old.project, name: old.name, size: old.size, hash: old.hash, savedOn: "Air", savedAt: Date(), seals: old.seals)) }
        expect(.twoVersions, try export())
        try vault.change { $0 = good }; XCTAssertNoThrow(try export())
    }

    // MARK: Damaged

    func testContentThatIsNotTheFile() throws {
        let vault = try open(), project = try vault.addProject(name: "Shop"), id = try vault.addFile(Data("made-up".utf8), name: "x.txt", project: project.id), junk = Data("junk".utf8)
        // The hash is right, but it isn't encrypted with the key of this file.
        try vault.change { next in
            var item = SealedFile(id: id, project: project.id, name: "x.txt", size: 7, hash: Data(SHA256.hash(data: junk)), savedOn: "Pro", savedAt: Date(), seals: [:])
            item.seals[next.mac] = try Vault.seal(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString(), item, self.key.publicKey)
            next.files = [item]
        }
        XCTAssertTrue(try vault.keep(content: junk, of: id))
        XCTAssertThrowsError(try vault.openFile(id: id, context: ok)) { guard case .vaultDamaged(let why)? = $0 as? PassRatError else { return XCTFail("\($0)") }; XCTAssertTrue(why.contains("x.txt")) }
    }

    func testVaultFromAnotherVersion() throws {
        _ = try open(); let url = root.appendingPathComponent("Pro/vault.json")
        for (text, why) in [(#"{"version":99}"#, "another version"), ("[]", "damaged"), (#"{"version":3}"#, "damaged")] {
            try Data(text.utf8).write(to: url)
            XCTAssertThrowsError(try open(), text) { XCTAssertTrue($0.localizedDescription.contains(why), "\($0)") }
            XCTAssertEqual(try Data(contentsOf: url), Data(text.utf8), "nothing was changed")
        }
    }

    func testPasskeyWithoutAKey() throws {
        let vault = try open(), page = "https://example.com"
        _ = try vault.makePasskey(PasskeyAsk(site: "example.com", challenge: "AAAA", account: "AAAA", username: "rat"), page: page)
        XCTAssertEqual(vault.contents.allPasskeys[0].scopes, [], "it is never shared by itself"); XCTAssertNil(Data(base64URL: "a+b=")); XCTAssertNil(Data(base64URL: String(repeating: "A", count: 8193)))
        try vault.change { next in next.allPasskeys[0].seals[next.mac] = try Vault.seal("not base64!", next.allPasskeys[0], self.key.publicKey) }
        expect(.badPasskey, try vault.usePasskey(id: vault.passkeys[0].id, PasskeyAsk(site: "example.com", challenge: "AAAA"), page: page, context: ok))
    }

    // MARK: Backups

    private struct Envelope: Codable { let passrat, rounds: Int; let salt, box: Data }

    func testBackupFromTheFirstVersion() throws {
        let vault = try open(), salt = Data(count: 16), items = [["site": "https://one.example", "username": "rat", "password": "made-up"]]
        let box = try AES.GCM.seal(JSONEncoder().encode(items), using: Backup.derive(phrase, salt, Backup.rounds)).combined!
        let restored = try Backup.restore(JSONEncoder().encode(Envelope(passrat: 1, rounds: Backup.rounds, salt: salt, box: box)), passphrase: phrase, into: vault)
        XCTAssertEqual(restored.added, 1); XCTAssertEqual(try vault.openPassword(id: vault.list()[0].id, context: ok).password, "made-up")
    }

    func testNotABackup() throws {
        let vault = try open()
        expect(.badBackup, try Backup.restore(Data("junk".utf8), passphrase: phrase, into: vault))
        // Fewer rounds would make a passphrase easy to guess, and too many would take forever.
        for (version, rounds) in [(9, Backup.rounds), (2, 1000), (2, 100_000_000)] { expect(.badBackup, try Backup.restore(JSONEncoder().encode(Envelope(passrat: version, rounds: rounds, salt: Data(), box: Data())), passphrase: phrase, into: vault)) }
        XCTAssertThrowsError(try Backup.derive(phrase, Data(count: 16), 0))
    }

    // MARK: Received from another device

    func testReceivedNextToOwn() throws {
        let vault = try open(), own = try vault.addProject(name: "Shop"), login = try vault.save(site: "one.example", username: "rat", password: "mine")
        try vault.saveSecrets([.init(name: "A", value: "mine")], project: own.id, environment: "dev")
        let theirs = Project(id: newID(), name: "Theirs", environments: ["dev"], changedAt: Date(), changedOn: "x")
        try receive(vault, logins: ["https://one.example"], projects: [vault.contents.projects[0], theirs], secrets: [(own.id, "A")])
        // A project that is here too stays this device's own.
        XCTAssertEqual(vault.projects.map { "\($0.name) \($0.received)" }, ["Shop false", "Theirs true"])
        XCTAssertNoThrow(try vault.editProject(id: own.id, name: "Shop 2", environments: ["dev"])); expect(.fromElsewhere, try vault.editProject(id: theirs.id, name: "Mine", environments: ["dev"]))
        // Keeping one of two versions would have to delete the other device's.
        expect(.fromElsewhere, try vault.keep(id: login.id, context: ok)); expect(.fromElsewhere, try vault.keepSecret(id: vault.contents.secrets[0].id, context: ok))
    }

    func testChangesThatCanNotBeSent() throws {
        let vault = try open(), project = Project(id: newID(), name: "Theirs", environments: ["dev"], changedAt: Date(), changedOn: "x"), owner = SoftKey().publicKey.x963Representation
        try receive(vault, logins: ["https://one.example"], projects: [project], secrets: [(project.id, "A"), (project.id, "B")], edits: Edits(grant: "g", logins: true, projects: [project.id]), owners: [Owner(id: newID(), publicKey: owner, syncKey: owner)])
        func send(_ name: String, _ value: String = "x", in environment: String = "dev", replacing old: String? = nil) throws { try vault.sendSecret(name: name, value: value, project: project.id, environment: environment, replacing: old) }
        expect(.badEnvironment, try send("C", in: "a b")); expect(.badSecretName, try send("1C")); expect(.emptySecret, try send("C", "")); expect(.secretNotFound, try send("C", replacing: "none")); expect(.secretExists, try send("A"))
        expect(.notFound, try vault.sendLogin(site: "one.example", username: "rat", password: "x", replacing: "none")); expect(.notFound, try vault.sendDelete(id: "none"))
        expect(.tooManyChanges, try send("C", String(repeating: "x", count: ChangeFile.size))); XCTAssertEqual(vault.waitingChanges, [])
        try vault.change { $0.changes = (0..<ChangeFile.most).map { _ in Change(id: self.newID(), replaces: ["x"]) } }
        expect(.tooManyChanges, try send("C")); XCTAssertEqual(vault.waitingChanges.count, ChangeFile.most)
    }

    func testDeletingSomethingTheMacRefused() throws {
        let vault = try open(), owner = SoftKey().publicKey.x963Representation, owners = [Owner(id: newID(), publicKey: owner, syncKey: owner)]
        try receive(vault, edits: Edits(grant: "g", logins: true, projects: []), owners: owners)
        try vault.sendLogin(site: "one.example", username: "rat", password: "x"); try vault.sendDelete(id: vault.list()[0].id)
        let first = try XCTUnwrap(vault.contents.changes?.first); XCTAssertEqual(vault.waitingChanges.map(\.deletes), [false, true])
        try receive(vault, edits: Edits(grant: "g", logins: true, projects: [], answers: [.init(id: first.id, refusal: .scope)]), owners: owners)
        XCTAssertEqual(vault.waitingChanges.map(\.refusal), [.scope], "it never got there, so nothing is left to delete")
    }

    // MARK: Changes from a device, on the Mac

    func testChangesAMacDoesNotTake() throws {
        let vault = try open(), device = newID(), theirs = SoftKey().publicKey, mac = otherMac(), project = try vault.addProject(name: "Shop", environments: ["dev"])
        _ = try vault.makePasskey(PasskeyAsk(site: "example.com", challenge: "AAAA", account: "AAAA"), page: "https://example.com")
        _ = try vault.addCodes([XCTUnwrap(CodeKey(name: "Bank", typed: "GEZDGNBV"))], context: ok)
        try vault.approve([mac], context: ok)
        try vault.setPerson(id: device, name: "iPhone", publicKey: theirs.x963Representation, syncKey: theirs.x963Representation, shared: [Sharing.logins, project.id], edits: true, context: ok)
        let grant = try XCTUnwrap(vault.people[0].edits), given = Vault.Shared(logins: [], retired: [], secrets: [], edits: Edits(grant: grant, logins: true, projects: [project.id]))
        func take(_ change: Change) throws -> [Edits.Answer] { try vault.take([change], from: device, given: given) }
        func secret(_ id: String, for readers: [String]) throws -> SealedSecret {
            var item = SealedSecret(id: id, project: project.id, environment: "dev", name: "A", savedOn: "iPhone", savedAt: Date(), seals: [:])
            for reader in readers { item.seals[reader] = try Vault.seal("x", item, theirs) }
            return item
        }
        let all = [device, vault.contents.mac, mac.id], change = newID()
        XCTAssertEqual(try take(Change(id: change, secret: secret(vault.contents.allPasskeys[0].id, for: all), grant: grant)), [.init(id: change, refusal: .damaged)], "that id is of a passkey")
        XCTAssertEqual(try take(Change(id: change, secret: secret(vault.codes[0].id, for: all), grant: grant)), [.init(id: change, refusal: .damaged)], "that id is of a sign-in code")
        XCTAssertEqual(try take(Change(id: change, secret: secret(newID(), for: [vault.contents.mac, mac.id]), grant: grant)), [.init(id: change, refusal: .damaged)], "the device can't open it itself")
        XCTAssertEqual(try take(Change(id: change, secret: secret(newID(), for: [device, vault.contents.mac]), grant: grant)), [], "one Mac couldn't open it, so it waits")
        XCTAssertTrue(vault.contents.secrets.isEmpty)
        XCTAssertEqual(try take(Change(id: change, secret: secret(newID(), for: all), grant: grant)), [.init(id: change)]); XCTAssertEqual(vault.contents.secrets.count, 1)
    }

    // MARK: Other Macs

    func testMacsThatAreNotTrusted() throws {
        let vault = try open(), gone = otherMac()
        try vault.change { $0.retired.insert(gone.id) }
        expect(.wasRemoved, try vault.approve([gone], context: ok))
        let theirs = SealedLogin(id: newID(), site: "https://one.example", username: "rat", savedOn: "Air", savedAt: Date(), seals: [:])
        try vault.merge(Vault.Shared(logins: [theirs], retired: []), from: otherMac()); XCTAssertEqual(vault.list(), [])
        // The same id for something else doesn't get into what is here.
        var mine = [theirs]
        Vault.join([SealedLogin(id: theirs.id, site: "https://evil.example", username: "rat", savedOn: "Air", savedAt: Date(), seals: ["x": Seal(encapsulatedKey: Data(), ciphertext: Data())])], into: &mine); XCTAssertEqual(mine, [theirs])
    }

    func testSavedDuringApproval() throws {
        let vault = try open(), mac = otherMac()
        try vault.save(site: "one.example", username: "rat", password: "1")
        key.during = { try vault.save(site: "two.example", username: "rat", password: "2") }
        try vault.approve([mac], context: ok)
        XCTAssertEqual(vault.contents.logins.count, 2); XCTAssertTrue(vault.contents.logins.allSatisfy { $0.seals[mac.id] != nil })
    }

    func testStopsSharing() throws {
        let vault = try open(), mac = otherMac(), ask = PasskeyAsk(site: "example.com", challenge: "AAAA", account: "AAAA")
        var made = Registration(); made[.givenName] = "Test"; try vault.saveRegistration(made)
        for _ in 0..<2 { _ = try vault.makePasskey(ask, page: "https://example.com") }
        try vault.approve([mac], context: ok); let me = vault.contents.mac
        XCTAssertTrue(vault.contents.allPasskeys.allSatisfy { $0.seals.count == 2 })
        // Only the other Mac can open the second one.
        try vault.change { $0.allPasskeys[1].seals[me] = nil }
        try vault.forgetMacs()
        XCTAssertEqual(vault.contents.allPasskeys.map { Array($0.seals.keys) }, [[me]]); XCTAssertEqual(vault.contents.allRegistrations.map { Array($0.seals.keys) }, [[me]]); XCTAssertEqual(try vault.openRegistration(context: ok), made)
    }

    // MARK: People

    func testPeople() throws {
        let vault = try open(), key = SoftKey().publicKey.x963Representation, id = newID()
        func set(_ id: String, _ name: String, _ shared: Set<String> = [Sharing.logins]) throws { try vault.setPerson(id: id, name: name, publicKey: key, syncKey: key, shared: shared, edits: false, context: ok) }
        expect(.badPersonName, try set(id, " "))
        try set(id, "zoe"); try set(newID(), "Adam"); XCTAssertEqual(vault.people.map(\.name), ["Adam", "zoe"])
        try vault.change { $0.retired.insert(id) }; expect(.wasRemoved, try set(id, "zoe"))
    }

    func testPersonDuringApproval() throws {
        let vault = try open(), theirs = SoftKey().publicKey.x963Representation, id = newID(), late = newID()
        func set(_ id: String) throws { try vault.setPerson(id: id, name: "PC", publicKey: theirs, syncKey: theirs, shared: [Sharing.logins], edits: false, context: ok) }
        try vault.save(site: "one.example", username: "rat", password: "1")
        // Saved while the owner was approving: that one is opened too.
        key.during = { try vault.save(site: "two.example", username: "rat", password: "2") }
        try set(id); XCTAssertEqual(vault.contents.logins.count, 2); XCTAssertTrue(vault.contents.logins.allSatisfy { $0.seals[id] != nil })
        // Removed while the owner was approving: that wins.
        key.during = { try vault.change { $0.retired.insert(late) } }
        expect(.wasRemoved, try set(late)); XCTAssertEqual(vault.people.map(\.id), [id]); XCTAssertTrue(vault.contents.logins.allSatisfy { $0.seals[late] == nil })
    }

    // MARK: Registration information

    func testRegistrationOddities() throws {
        let titles = Registration.Kind.allCases.map(\.title); XCTAssertEqual(Set(titles).count, titles.count); XCTAssertEqual(Registration.Kind.name.title, "Full name")
        let vault = try open(); var made = Registration(); made[.givenName] = "First"; try vault.saveRegistration(made)
        XCTAssertEqual(vault.contents.allRegistrations[0].scopes, [], "it is never shared by itself")
        // Two Macs saved it at the same time. The newest counts.
        made[.givenName] = "Second"
        var newer = SealedRegistration(id: newID(), savedOn: "Air", savedAt: Date().addingTimeInterval(60), seals: [:])
        newer.seals[vault.contents.mac] = try Vault.seal(String(decoding: JSONEncoder().encode(made), as: UTF8.self), newer, key.publicKey)
        try vault.change { $0.allRegistrations.insert(newer, at: 0) }; XCTAssertEqual(try vault.openRegistration(context: ok)[.givenName], "Second")
    }

    func testLoginDeletedDuringApproval() throws {
        let vault = try open(), login = try vault.save(site: "one.example", username: "rat", password: "1")
        key.during = { try vault.delete(id: login.id) }
        expect(.notFound, try vault.replacePassword(id: login.id, with: "2", context: ok)); XCTAssertEqual(vault.list(), [])
    }

    // MARK: GitHub

    func testTwoProjectsWithOneID() throws {
        let vault = try open(); _ = try vault.addProject(name: "Shop"); try vault.change { $0.projects.append($0.projects[0]) }
        XCTAssertEqual(vault.matches(["A"], project: nil, environment: "dev").map(\.state), [.missing])
    }

    // MARK: The security chip

    /// A key in this Mac's chip that needs no approval, so no window opens.
    func testRealKey() throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("needs a Mac with a Secure Enclave") }
        let real = try EnclaveKey(blob: SecureEnclave.P256.KeyAgreement.PrivateKey().dataRepresentation), item = SealedLogin(id: newID(), site: "https://one.example", username: "rat", savedOn: "Pro", savedAt: Date(), seals: [:])
        let seal = try Vault.seal("made-up", item, real.publicKey)
        XCTAssertEqual(try real.open(encapsulatedKey: seal.encapsulatedKey, ciphertext: seal.ciphertext, binding: item.binding, context: ok), Data("made-up".utf8))
        XCTAssertThrowsError(try real.open(encapsulatedKey: seal.encapsulatedKey, ciphertext: seal.ciphertext, binding: Data("other".utf8), context: ok))
        XCTAssertThrowsError(try EnclaveKey.access("made up" as CFString, .privateKeyUsage))
        // The key for the sync files is made once.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let first = try Sharing.chipKey(directory: root); XCTAssertEqual(try Sharing.chipKey(directory: root).publicKey.x963Representation, first.publicKey.x963Representation)
        let sharing = try Sharing.openOnThisMac(vault: open(), directory: root) { _ in throw StoreProblem.noKey }; XCTAssertEqual(sharing.me.syncKey, first.publicKey.x963Representation)
    }
}
