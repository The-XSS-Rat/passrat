import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// What a joined device can do with what it got, and taking one own Mac away.
final class DeviceTests: XCTestCase {
    var root: URL!
    let bucket = MemoryStore(), ok = LAContext(), place = R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!

    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func open(_ name: String, _ key: SoftKey) throws -> Vault {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try Vault(directory: dir, key: key, name: name)
    }
    func mac(_ name: String) throws -> (vault: Vault, sharing: Sharing) {
        let vault = try open(name, SoftKey())
        let sharing = Sharing(vault: vault, directory: root.appendingPathComponent(name), syncKey: P256.KeyAgreement.PrivateKey()) { _ in self.bucket }
        _ = try sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
        return (vault, sharing)
    }

    func testReceivedItemsWorkButCantBeChanged() throws {
        let pro = try open("Pro", SoftKey()), airKey = SoftKey(), device = UUID().uuidString.lowercased()
        var air = try open("Air", airKey)
        let sync = P256.KeyAgreement.PrivateKey().publicKey.x963Representation, me = pro.thisMac(syncKey: sync)
        try pro.save(site: "one.example", username: "rat", password: "1")
        let work = try pro.addProject(name: "work")
        try pro.saveSecrets([.init(name: "KEY", value: "k")], project: work.id, environment: "dev")
        let content = Data("made-up file".utf8), file = try pro.addFile(content, name: "a.txt", project: work.id)
        func share(_ scopes: Set<String>) throws -> Vault.Shared {
            try pro.setPerson(id: device, name: "Air", publicKey: airKey.publicKey.x963Representation, syncKey: sync, shared: scopes, edits: false, context: ok)
            return snapshot()
        }
        func snapshot() -> Vault.Shared { var out = pro.content(for: pro.people[0], from: pro.shared, me: me); out.at = Date(); return out }
        try air.save(site: "own.example", username: "rat", password: "own")
        let own = air.contents

        // All logins, also one that is saved later without anyone's approval.
        XCTAssertTrue(try air.receive(share([Sharing.logins, work.id]), as: device))
        try pro.save(site: "later.example", username: "rat", password: "2")
        let old = snapshot()
        XCTAssertTrue(try air.receive(old, as: device))
        air = try open("Air", airKey) // also after a restart
        XCTAssertEqual(air.list().map { "\($0.title) \($0.received) \($0.ready)" }, ["https://later.example true true", "https://one.example true true", "https://own.example false true"])
        XCTAssertEqual(try air.list().map { try air.openPassword(id: $0.id, context: ok).password }, ["2", "1", "own"])
        XCTAssertEqual(air.projects.map(\.received), [true])
        let secret = air.secrets(project: work.id)[0]
        XCTAssertTrue(secret.received && secret.ready)
        XCTAssertEqual(try air.openSecrets(ids: [secret.id], context: ok), ["KEY": "k"])
        XCTAssertEqual(air.receivedFilesMissing, [file])
        XCTAssertTrue(try air.keep(content: XCTUnwrap(pro.content(of: file)), of: file))
        XCTAssertEqual(try air.openFile(id: file, context: ok).data, content); XCTAssertEqual(air.receivedFilesMissing, [])

        // Nothing received can be changed, or gets into what this Mac sends or backs up.
        let one = air.list()[1]
        for change in [{ try air.delete(id: one.id) }, { try air.deleteProject(id: work.id) }, { try air.deleteSecret(id: secret.id) }, { try air.deleteFile(id: file) },
                       { try air.editProject(id: work.id, name: "x", environments: ["dev"]) }, { try air.saveSecrets([.init(name: "A", value: "b")], project: work.id, environment: "dev") },
                       { try air.addFile(content, name: "b.txt", project: work.id) }] as [() throws -> Void] {
            XCTAssertThrowsError(try change()) { XCTAssertEqual($0 as? PassRatError, .fromElsewhere) }
        }
        XCTAssertEqual(air.shared.logins, own.logins); XCTAssertEqual(air.shared.secrets, []); XCTAssertEqual(air.shared.files, []); XCTAssertEqual(air.shared.projects, [])
        let backup = try Backup.export(air, passphrase: "made-up passphrase", context: ok), fresh = try open("Fresh", SoftKey())
        XCTAssertEqual(try Backup.restore(backup, passphrase: "made-up passphrase", into: fresh).added, 1)

        // Less is shared, an older file can't bring it back, and leaving takes away only what was received.
        XCTAssertTrue(try air.receive(share(["login/https://one.example/rat"]), as: device))
        XCTAssertFalse(try air.receive(old, as: device))
        XCTAssertFalse(try air.receive(Vault.Shared(logins: [], retired: []), as: device))
        XCTAssertEqual(air.list().map(\.title), ["https://one.example", "https://own.example"])
        XCTAssertEqual(air.projects, []); XCTAssertFalse(FileManager.default.fileExists(atPath: air.contentURL(file).path))
        try air.forgetReceived()
        XCTAssertEqual(air.contents, own)
    }

    func testRemovingOneOwnMac() throws {
        let macs = try ["Pro", "Air", "Old"].map(mac)
        func settle() { for _ in 0..<5 { macs.forEach { $0.sharing.sync() } } }
        settle()
        for _ in 0..<3 { for m in macs { for found in m.sharing.state.found { try m.sharing.approve(found, context: ok) } }; settle() }
        XCTAssertEqual(macs.map(\.vault.macs.count), [2, 2, 2])
        try macs[0].vault.save(site: "one.example", username: "rat", password: "1")
        settle()
        // Saved on the Mac that goes, and not yet taken in elsewhere.
        try macs[2].vault.save(site: "last.example", username: "rat", password: "2"); macs[2].sharing.sync()

        let gone = try XCTUnwrap(macs[0].vault.macs.first { $0.name == "Old" })
        try macs[0].sharing.remove(mac: gone.id)
        macs[1].sharing.sync(); macs[0].sharing.sync(); macs[1].sharing.sync()
        for m in macs.prefix(2) {
            XCTAssertEqual(m.vault.macs.count, 1); XCTAssertEqual(m.vault.list().map(\.title), ["https://last.example", "https://one.example"])
            XCTAssertFalse(m.vault.contents.logins.contains { $0.seals[gone.id] != nil })
            XCTAssertEqual(m.vault.contents.exposed.count, 2, "both were readable on the Mac that is gone")
        }
        XCTAssertFalse(bucket.files.keys.contains { $0.contains(gone.id) && $0 != "\(gone.id)_\(gone.id).passrat-sync" })

        // It may still have the key for the bucket, but nothing goes to it or comes from it any more.
        try macs[2].vault.save(site: "evil.example", username: "rat", password: "3"); macs[2].sharing.sync()
        try macs[0].vault.save(site: "new.example", username: "rat", password: "4")
        try macs[2].sharing.share(in: root); try macs[0].sharing.share(in: root)
        settle()
        XCTAssertEqual(macs[0].vault.list().map(\.title), macs[1].vault.list().map(\.title))
        XCTAssertFalse(macs[0].vault.list().contains { $0.title.contains("evil") }); XCTAssertFalse(macs[2].vault.list().contains { $0.title.contains("new") })
        XCTAssertEqual(macs[0].sharing.state.found, [])
    }

    /// Both sides with the real Worker on this Mac: PASSRAT_WORKER="$(line that Tests/phone/worker.mjs prints)" swift test --filter DeviceTests
    func testJoinThroughTheRealWorker() throws {
        final class Tokens: TokenPlace { var token: String?; func load() -> String? { token }; func save(_ token: String) { self.token = token }; func delete() { token = nil } }
        guard let parts = ProcessInfo.processInfo.environment["PASSRAT_WORKER"]?.split(separator: " "), parts.count == 2 else { throw XCTSkip("only by hand") }
        let pro = try open("Pro", SoftKey()), air = try open("Air", SoftKey()), place = R2Place(endpoint: URL(string: "http://127.0.0.1:\(parts[1])")!, bucket: "passrat")
        let sharing = Sharing(vault: pro, directory: root.appendingPathComponent("Pro"), syncKey: P256.KeyAgreement.PrivateKey())
        _ = try sharing.moveToCloud(place, store: R2Store(place: place, key: R2Key(id: "test-id", secret: "test-secret")), leaveOut: [], tidy: false)
        try sharing.setWorker("worker.example")
        try pro.save(site: "one.example", username: "rat", password: "1")
        let work = try pro.addProject(name: "work"), content = Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let file = try pro.addFile(content, name: "a.bin", project: work.id)
        let member = Member(directory: root.appendingPathComponent("Air"), vault: air, syncKey: P256.KeyAgreement.PrivateKey(), tokens: Tokens(), files: true) { _ in WorkerLine(base: URL(string: String(parts[0]))!, agent: "PassRat-Mac/test") }
        // Twice, because a removed device has to be able to come back.
        for _ in 0..<2 {
            let serial = try sharing.makeSerial(name: "Air", shared: [Sharing.logins, work.id], edits: false)
            try member.join(serial)
            for _ in 0..<6 { sharing.sync(); try member.sync() }
            let waiting = try XCTUnwrap(sharing.state.serials.first), number = try XCTUnwrap(waiting.number)
            XCTAssertEqual(member.state, .joining(number: number)); XCTAssertEqual(air.list(), [])
            try sharing.approve(serial: waiting.id, number: number, context: ok)
            try member.sync()
            XCTAssertEqual(member.state, .joined)
            XCTAssertEqual(try air.openPassword(id: XCTUnwrap(air.list().first { $0.title.contains("one") }).id, context: ok).password, "1")
            XCTAssertEqual(try air.openFile(id: file, context: ok).data, content)
            try pro.save(site: "later.example", username: "rat", password: "2"); sharing.sync(); try member.sync()
            XCTAssertEqual(air.list().count, 2)
            try sharing.remove(person: XCTUnwrap(pro.people.first).id)
            XCTAssertThrowsError(try member.sync()) { XCTAssertEqual($0 as? MemberProblem, .cutOff) }
            XCTAssertEqual(member.state, .cutOff); XCTAssertEqual(air.list(), []); XCTAssertEqual(air.projects, [])
        }
    }
}
