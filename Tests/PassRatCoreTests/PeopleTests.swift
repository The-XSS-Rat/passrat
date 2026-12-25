import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// Someone else's device, written from FORMAT.md without using `Sharing`, the way the Windows app does it.
final class PeopleTests: XCTestCase {
    final class PC {
        let id = UUID().uuidString.lowercased(), key = SoftKey(), sync = P256.KeyAgreement.PrivateKey()
        lazy var pairing = Pairing(me: Mac(id: id, name: "PC", publicKey: key.publicKey.x963Representation, syncKey: sync.publicKey.x963Representation))

        func step(_ bucket: MemoryStore) throws {
            pairing.step(try bucket.files.filter { $0.key.hasSuffix(".passrat-mac") && $0.key != "\(id).passrat-mac" }.map { try JSONDecoder().decode(Card.self, from: $0.value) })
            bucket.files["\(id).passrat-mac"] = try JSONEncoder().encode(pairing.card)
        }
        func inbox(_ bucket: MemoryStore, from owner: Mac) throws -> Vault.Shared? {
            guard let data = bucket.files["\(owner.id)_\(id).passrat-sync"] else { return nil }
            let key = try sync.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: owner.syncKey!))
                .hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("passrat-sharing-v2".utf8), outputByteCount: 32)
            return try JSONDecoder().decode(Vault.Shared.self, from: AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: Data("\(owner.id)>\(id)".utf8)))
        }
        func values(_ shared: Vault.Shared) throws -> [String] {
            try shared.secrets!.map { item in
                XCTAssertEqual(Array(item.seals.keys), [id])
                let seal = item.seals[id]!
                return "\(item.environment)/\(item.name)=\(String(decoding: try key.open(encapsulatedKey: seal.encapsulatedKey, ciphertext: seal.ciphertext, binding: item.binding, context: LAContext()), as: UTF8.self))"
            }.sorted()
        }
    }

    var root: URL!
    let bucket = MemoryStore(), ok = LAContext(), place = R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!

    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func mac(_ name: String) throws -> (vault: Vault, sharing: Sharing) {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vault = try Vault(directory: dir, key: SoftKey(), name: name)
        let sharing = Sharing(vault: vault, directory: dir, syncKey: P256.KeyAgreement.PrivateKey()) { _ in self.bucket }
        _ = try sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
        return (vault, sharing)
    }

    func testAPersonGetsOnlyWhatIsShared() throws {
        let a = try mac("Pro"), b = try mac("Air"), pc = PC()
        for _ in 0..<4 { a.sharing.sync(); b.sharing.sync() }
        for m in [a, b] { try m.sharing.approve(m.sharing.state.found[0], context: ok) }
        for _ in 0..<4 { a.sharing.sync(); b.sharing.sync() }
        XCTAssertEqual(a.sharing.state.sharedWith.count, 1)

        try a.vault.save(site: "bank.example", username: "rat", password: "never")
        let work = try a.vault.addProject(name: "work", environments: ["dev", "prod"]), home = try a.vault.addProject(name: "home", environments: ["dev", "secretenv"])
        try a.vault.saveSecrets([.init(name: "W", value: "1")], project: work.id, environment: "dev")
        try a.vault.saveSecrets([.init(name: "ONE", value: "2"), .init(name: "OTHER", value: "never")], project: home.id, environment: "dev")
        try a.sharing.share(in: root)
        for _ in 0..<4 { a.sharing.sync(); try pc.step(bucket) }
        let found = try XCTUnwrap(a.sharing.state.found.first)
        XCTAssertEqual(found.number, pc.pairing.matches[0].number)
        XCTAssertNil(try pc.inbox(bucket, from: pc.pairing.matches[0].mac), "nothing before approval")
        try a.sharing.approve(found, name: "Sam", shared: [work.id, "\(home.id)/dev/ONE"], context: ok)

        let owner = pc.pairing.matches[0].mac
        var got = try XCTUnwrap(pc.inbox(bucket, from: owner))
        XCTAssertEqual(try pc.values(got), ["dev/ONE=2", "dev/W=1"])
        XCTAssertEqual(got.logins, []); XCTAssertEqual(got.retired, []); XCTAssertNil(got.people); XCTAssertNil(got.name); XCTAssertEqual(got.kind, "member")
        XCTAssertEqual(got.projects?.first { $0.id == home.id }?.environments, ["dev"])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(got), as: UTF8.self).contains("OTHER"))
        XCTAssertEqual(got.owners?.count, 2)
        // `PASSRAT_EXAMPLE=file swift test` writes a made-up example for the Windows app.
        if let out = ProcessInfo.processInfo.environment["PASSRAT_EXAMPLE"] {
            let name = "\(owner.id)_\(pc.id).passrat-sync"
            let example = ["device": pc.id, "sealingPrivate": pc.key.key.rawRepresentation.base64EncodedString(), "syncPrivate": pc.sync.rawRepresentation.base64EncodedString(),
                           "owner": owner.id, "ownerSyncPublic": owner.syncKey!.base64EncodedString(), "name": name, "file": bucket.files[name]!.base64EncodedString(), "values": "dev/ONE=2, dev/W=1"]
            try JSONSerialization.data(withJSONObject: example, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: out))
        }

        // The other Mac knows too: what it saves reaches the PC, also a new value for the single secret.
        b.sharing.sync()
        XCTAssertEqual(b.vault.people.map(\.name), ["Sam"])
        try b.vault.saveSecrets([.init(name: "ONE", value: "3")], project: home.id, environment: "dev")
        try b.vault.saveSecrets([.init(name: "NEW", value: "4")], project: work.id, environment: "prod")
        b.sharing.sync(); a.sharing.sync()
        let air = try XCTUnwrap(got.owners?.first { $0.id != owner.id })
        for from in [owner, Mac(id: air.id, name: "", publicKey: air.publicKey, syncKey: air.syncKey)] {
            XCTAssertEqual(try pc.values(XCTUnwrap(pc.inbox(bucket, from: from))), ["dev/ONE=3", "dev/W=1", "prod/NEW=4"])
        }

        // A file from the PC changes nothing, whatever is in it.
        let before = a.vault.contents
        let key = try pc.sync.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: owner.syncKey!))
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("passrat-sharing-v2".utf8), outputByteCount: 32)
        let evil = Vault.Shared(logins: [], retired: Set(before.logins.map(\.id) + before.secrets.map(\.id)))
        bucket.files["\(pc.id)_\(owner.id).passrat-sync"] = try AES.GCM.seal(try JSONEncoder().encode(evil), using: key, authenticating: Data("\(pc.id)>\(owner.id)".utf8)).combined
        a.sharing.sync()
        XCTAssertEqual(a.vault.contents, before)
        XCTAssertThrowsError(try a.sharing.approve(found, context: ok), "an employee's PC can't become an own Mac")

        // Less access, while the other Mac hasn't heard yet and still sends the old seals.
        try a.sharing.edit(person: pc.id, name: "Sam", shared: [work.id], edits: false, context: ok)
        got = try XCTUnwrap(pc.inbox(bucket, from: owner))
        XCTAssertEqual(try pc.values(got), ["dev/W=1", "prod/NEW=4"])
        XCTAssertEqual(a.vault.secrets(project: home.id).filter(\.exposed).map(\.name), ["ONE"])
        try a.sharing.remove(person: pc.id)
        XCTAssertNil(try pc.inbox(bucket, from: owner))
        for _ in 0..<3 { b.sharing.sync(); a.sharing.sync() }
        XCTAssertFalse(bucket.files.keys.contains { $0.hasSuffix("_\(pc.id).passrat-sync") })
        for m in [a, b] {
            XCTAssertTrue(m.vault.people.isEmpty)
            XCTAssertFalse(m.vault.contents.secrets.contains { $0.seals[pc.id] != nil })
            XCTAssertEqual(Set(m.vault.projects.flatMap { m.vault.secrets(project: $0.id) }.filter(\.exposed).map(\.name)), ["ONE", "W", "NEW"])
        }
        try b.vault.saveSecrets([.init(name: "ONE", value: "5")], project: home.id, environment: "dev")
        for _ in 0..<2 { b.sharing.sync(); a.sharing.sync() }
        XCTAssertFalse(a.vault.secrets(project: home.id).contains(where: \.exposed), "a new value clears the warning")
    }

    /// The made-up examples the Windows app is tested with.
    func testWindowsExamples() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("examples.json")
        let all = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any], pair = all["pair"] as! [String: String]
        func data(_ text: Any?) -> Data { Data(base64Encoded: text as! String)! }
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: data(pair["macPrivate"])).sharedSecretFromKeyAgreement(with: .init(x963Representation: data(pair["pcPublic"])))
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("passrat-sharing-v2".utf8), outputByteCount: 32)
        XCTAssertEqual(key.withUnsafeBytes { Data($0) }, data(pair["key"]))
        XCTAssertEqual(try AES.GCM.open(.init(combined: data(pair["file"])), using: key, authenticating: Data("\(pair["from"]!)>\(pair["to"]!)".utf8)), Data(pair["plain"]!.utf8))
        let reader = try P256.KeyAgreement.PrivateKey(rawRepresentation: data(all["readerPrivate"]))
        for seal in all["seals"] as! [[String: Any]] {
            let parts = seal["parts"] as! [String]
            let binding = parts.count == 3 ? SealedLogin(id: parts[0], site: parts[1], username: parts[2], savedOn: "", savedAt: Date(), seals: [:]).binding
                : SealedSecret(id: parts[1], project: parts[2], environment: parts[3], name: parts[4], savedOn: "", savedAt: Date(), seals: [:]).binding
            XCTAssertEqual(binding, data(seal["binding"]))
            var open = try HPKE.Recipient(privateKey: reader, ciphersuite: Scheme.suite, info: Scheme.info, encapsulatedKey: data(seal["encapsulatedKey"]))
            XCTAssertEqual(String(decoding: try open.open(data(seal["ciphertext"]), authenticating: binding), as: UTF8.self), seal["value"] as? String)
        }
    }
}
