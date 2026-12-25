import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

final class FileTests: XCTestCase {
    struct TestMac { let vault: Vault; let sharing: Sharing; let key: SoftKey; let syncKey: P256.KeyAgreement.PrivateKey }
    var root: URL!
    let bucket = MemoryStore(), ok = LAContext(), place = R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!
    let made = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }) + Data("made-up".utf8)

    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func mac(_ name: String, key: SoftKey = SoftKey(), syncKey: P256.KeyAgreement.PrivateKey = .init()) throws -> TestMac {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vault = try Vault(directory: dir, key: key, name: name)
        return TestMac(vault: vault, sharing: Sharing(vault: vault, directory: dir, syncKey: syncKey) { _ in self.bucket }, key: key, syncKey: syncKey)
    }
    func settle(_ macs: TestMac...) { for _ in 0..<4 { macs.forEach { $0.sharing.sync() } } }
    func contents(_ m: TestMac) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("\(m.vault.name)/files").path)) ?? []).sorted() }
    func stored(_ ending: String) -> [String] { bucket.files.keys.filter { $0.hasSuffix(ending) }.sorted() }

    func testFiles() throws {
        let m = try mac("Pro"), project = try m.vault.addProject(name: "work")
        let id = try m.vault.addFile(made, name: "cert.p12", project: project.id)
        XCTAssertEqual(m.key.opens, 0, "saving needs no approval")
        let url = root.appendingPathComponent("Pro/files/\(id).bin"), box = try Data(contentsOf: url)
        XCTAssertNil(box.range(of: Data("made-up".utf8)))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        let again = try mac("Pro", key: m.key, syncKey: m.syncKey)
        XCTAssertEqual(try again.vault.openFile(id: id, context: ok).data, made)
        for bad in ["", "../x", "a/b", ".hidden", "a\nb", "a:b"] { XCTAssertThrowsError(try m.vault.addFile(made, name: bad, project: project.id), bad) }
        XCTAssertThrowsError(try m.vault.addFile(made, name: "x", project: "none"))
        XCTAssertThrowsError(try m.vault.addFile(Data(count: Vault.largestFile + 1), name: "big", project: project.id))
        XCTAssertEqual(contents(m), ["\(id).bin"], "nothing is left of what was refused")

        // Damaged or swapped content is refused.
        let other = try m.vault.addFile(Data("other".utf8), name: "other.txt", project: project.id)
        try Data(contentsOf: root.appendingPathComponent("Pro/files/\(other).bin")).write(to: url)
        XCTAssertThrowsError(try m.vault.openFile(id: id, context: ok))
        try box.write(to: url)
        // A backup holds them, for another Mac.
        let backup = try Backup.export(m.vault, passphrase: "a long made-up phrase", context: ok), fresh = try mac("New")
        XCTAssertEqual(try Backup.restore(backup, passphrase: "a long made-up phrase", into: fresh.vault).added, 2)
        let back = fresh.vault.files(project: fresh.vault.projects[0].id)
        XCTAssertEqual(back.map(\.name), ["cert.p12", "other.txt"])
        XCTAssertEqual(try fresh.vault.openFile(id: back[0].id, context: ok).data, made)
        XCTAssertEqual(try Backup.restore(backup, passphrase: "a long made-up phrase", into: fresh.vault).skipped, 2)

        let new = try m.vault.addFile(Data("new".utf8), name: "cert.p12", project: project.id)
        XCTAssertEqual(contents(m), ["\(new).bin", "\(other).bin"].sorted(), "a replaced file is really gone")
        try m.vault.deleteProject(id: project.id)
        XCTAssertEqual(contents(m), [])
    }

    func testUpgradeFrom06() throws {
        let m = try mac("Pro"), project = try m.vault.addProject(name: "work")
        try m.vault.saveSecrets([.init(name: "K", value: "v")], project: project.id, environment: "dev")
        let url = root.appendingPathComponent("Pro/vault.json")
        var old = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        old["version"] = 3; old["files"] = nil
        try JSONSerialization.data(withJSONObject: old).write(to: url)
        let next = try mac("Pro", key: m.key, syncKey: m.syncKey)
        XCTAssertEqual(try next.vault.openSecrets(ids: next.vault.secrets(project: project.id).map(\.id), context: ok), ["K": "v"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Pro/vault-before-0.7.json").path))
        _ = try next.vault.addFile(made, name: "a", project: project.id)
        XCTAssertEqual(try mac("Pro", key: m.key, syncKey: m.syncKey).vault.files(project: project.id).count, 1)
    }

    func testFilesReachTheOtherMacAndTheBucketIsCleaned() throws {
        let a = try mac("Pro"), b = try mac("Air"), work = try a.vault.addProject(name: "work"), home = try a.vault.addProject(name: "home")
        let one = try a.vault.addFile(made, name: "one", project: work.id), stays = try a.vault.addFile(made, name: "stays", project: home.id)
        let report = try a.sharing.moveToCloud(place, store: bucket, leaveOut: [home.id], tidy: false)
        XCTAssertEqual(report.files, 1)
        XCTAssertEqual(stored("passrat-file"), ["\(one).passrat-file"])
        XCTAssertFalse(bucket.files.values.contains { $0.range(of: Data("made-up".utf8)) != nil })
        _ = try b.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
        settle(a, b)
        for m in [a, b] { try m.sharing.approve(XCTUnwrap(m.sharing.state.found.first), context: ok) }
        settle(a, b)
        XCTAssertNil(a.sharing.state.problem); XCTAssertNil(b.sharing.state.problem)
        XCTAssertEqual(try b.vault.openFile(id: one, context: ok).data, made)
        XCTAssertFalse(contents(b).contains("\(stays).bin"))

        // Wrong content in the bucket isn't taken, and arrives once it is right again.
        let two = try a.vault.addFile(Data("two".utf8), name: "two", project: work.id)
        a.sharing.sync()
        let good = bucket.files["\(two).passrat-file"]!
        bucket.files["\(two).passrat-file"] = Data("evil".utf8); b.sharing.sync()
        XCTAssertThrowsError(try b.vault.openFile(id: two, context: ok))
        XCTAssertEqual(b.vault.filesMissing, ["two"])
        bucket.files["\(two).passrat-file"] = good; b.sharing.sync()
        XCTAssertEqual(try b.vault.openFile(id: two, context: ok).data, Data("two".utf8))

        try b.vault.deleteFile(id: two); settle(a, b)
        XCTAssertEqual(stored("passrat-file"), ["\(one).passrat-file"]); XCTAssertFalse(contents(a).contains("\(two).bin"))
        // One added on a Mac that hasn't heard that the project is gone.
        try a.vault.deleteProject(id: work.id)
        _ = try b.vault.addFile(made, name: "late", project: work.id)
        b.sharing.sync(); settle(a, b)
        XCTAssertEqual(stored("passrat-file"), []); XCTAssertEqual(contents(b), []); XCTAssertEqual(contents(a), ["\(stays).bin"])
    }

    func testMovingOutTakesFilesAlong() throws {
        let a = try mac("Pro"), work = try a.vault.addProject(name: "work"), one = try a.vault.addFile(made, name: "one", project: work.id)
        _ = try a.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
        try a.sharing.setLeaveOut([work.id])
        XCTAssertEqual(stored("passrat-file"), ["\(one).passrat-file"], "right after a change it isn't known who else uses it")
        try a.sharing.setLeaveOut([])
        try a.sharing.moveFromCloud(to: nil, tidy: true)
        XCTAssertEqual(bucket.files.keys.sorted(), [])
        XCTAssertEqual(try a.vault.openFile(id: one, context: ok).data, made)
    }

    // MARK: Links

    func testOneTimeLinks() throws {
        let m = try mac("Pro")
        XCTAssertThrowsError(try m.sharing.makeLink(.text("x"), label: "x", lasts: 60)) { XCTAssertEqual($0 as? StoreProblem, .needsCloud) }
        _ = try m.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
        XCTAssertThrowsError(try m.sharing.makeLink(.text("x"), label: "x", lasts: 60)) { XCTAssertEqual($0 as? StoreProblem, .noWorker) }
        try m.sharing.setWorker("passrat.example.workers.dev")
        let address = try m.sharing.makeLink(.text("made-up value 🐀"), label: "private label", lasts: 3600), url = URL(string: address)!
        XCTAssertEqual(url.host, "passrat.example.workers.dev"); XCTAssertEqual(url.fragment?.count, 43)
        let id = url.lastPathComponent, box = bucket.files["link-\(id).bin"]!
        XCTAssertFalse(bucket.files.contains { $0.value.range(of: Data("private label".utf8)) != nil || $0.value.range(of: Data("made-up".utf8)) != nil })
        let kept = String(decoding: try Data(contentsOf: root.appendingPathComponent("Pro/links.json")), as: UTF8.self)
        XCTAssertFalse(kept.contains(url.fragment!) || kept.contains("made-up"))
        // `PASSRAT_LINK=file swift test` writes this one for the Worker's test.
        if let out = ProcessInfo.processInfo.environment["PASSRAT_LINK"] {
            try JSONSerialization.data(withJSONObject: ["id": id, "key": url.fragment!, "file": box.base64EncodedString(), "value": "made-up value 🐀"], options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: out))
        }
        XCTAssertEqual(try m.sharing.links().map(\.isOver), [false])
        // What the Worker does when it is opened.
        bucket.files["link-\(id).bin"] = nil; bucket.files["link-\(id).json"] = nil; bucket.files["opened-\(id).json"] = Data("{\"at\":1800000000}".utf8)
        XCTAssertEqual(try m.sharing.links().first?.opened, Date(timeIntervalSince1970: 1_800_000_000))

        let second = URL(string: try m.sharing.makeLink(.file(name: "a.pdf", data: made), label: "a.pdf", lasts: 3600))!.lastPathComponent
        try m.sharing.cancelLink(id: second)
        XCTAssertNil(bucket.files["link-\(second).bin"]); XCTAssertEqual(try m.sharing.links().first?.cancelled, true)
        let third = URL(string: try m.sharing.makeLink(.text("x"), label: "x", lasts: 3600))!.lastPathComponent
        bucket.files["link-\(third).json"] = nil
        XCTAssertEqual(try m.sharing.links().first?.cancelled, true, "cancelled on the admin page")
    }

    // MARK: Serial keys

    func testSerialExample() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("serial-example.json")
        let example = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any], proof = example["proof"] as! [String: String]
        func data(_ text: Any?) -> Data { Data(base64Encoded: text as! String)! }
        let text = example["serial"] as! String, serial = try XCTUnwrap(Serial(text))
        XCTAssertEqual(serial.random, data(example["random"])); XCTAssertEqual(serial.text, text); XCTAssertEqual(serial.host, "vault.example.com")
        XCTAssertEqual(serial.access, data(example["access"])); XCTAssertEqual(serial.pair, data(example["pair"])); XCTAssertEqual(serial.id, example["id"] as? String)
        XCTAssertEqual(Serial.proof(serial.pair, proof["device"]!, data(proof["publicKey"]), data(proof["syncKey"])), data(proof["value"]))
        XCTAssertEqual(Serial(text.lowercased().replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "l").replacingOccurrences(of: "-", with: " ")), serial)
        for bad in ["", "PR1-", text.replacingOccurrences(of: "9185", with: "9186"), text.replacingOccurrences(of: "@", with: ""), text + "/x", String(text.dropFirst(4))] { XCTAssertNil(Serial(bad), bad) }
        for _ in 0..<50 { let one = Serial(host: "a.example.com"); XCTAssertEqual(Serial(one.text), one) }
    }

    func testAPCWithASerialKey() throws {
        let first = try mac("Pro")
        _ = try first.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
        // Opened again, because right after a move it looks for the person's other Macs.
        let m = try mac("Pro", key: first.key, syncKey: first.syncKey), work = try m.vault.addProject(name: "work"), home = try m.vault.addProject(name: "home")
        try m.vault.saveSecrets([.init(name: "K", value: "v")], project: work.id, environment: "dev")
        try m.vault.saveSecrets([.init(name: "NEVER", value: "x")], project: home.id, environment: "dev")
        let shared = try m.vault.addFile(made, name: "shared.p12", project: work.id), single = try m.vault.addFile(made, name: "single", project: home.id)
        _ = try m.vault.addFile(made, name: "private", project: home.id)
        try m.sharing.setWorker("w.example.com")
        let text = try m.sharing.makeSerial(name: "Sam", shared: [work.id, "\(home.id)//\(single)"], edits: false), serial = Serial(text)!
        XCTAssertFalse(String(decoding: try Data(contentsOf: root.appendingPathComponent("Pro/serials.json")), as: UTF8.self).contains(serial.random.base64EncodedString()))
        XCTAssertFalse(bucket.files.contains { $0.value.range(of: Data("Sam".utf8)) != nil })
        let file = try JSONSerialization.jsonObject(with: bucket.files["serial-\(serial.id).json"]!) as! [String: Any]
        XCTAssertEqual(file["owner"] as? String, m.sharing.me.id)
        XCTAssertEqual(file["proof"] as? String, Serial.proof(serial.pair, m.sharing.me.id, m.sharing.me.publicKey, m.sharing.me.syncKey!).base64EncodedString())
        m.sharing.sync()
        XCTAssertEqual(m.sharing.state.serials.map(\.used), [false])

        // A PC, the way the Worker passes it on. `pair` is what it worked out from the serial key.
        let pc = PeopleTests.PC(), mine = "\(m.sharing.me.id).passrat-mac"
        func step(_ pair: Data) throws {
            if let data = bucket.files[mine] { pc.pairing.step([try JSONDecoder().decode(Card.self, from: data)]) }
            var card = try JSONSerialization.jsonObject(with: JSONEncoder().encode(pc.pairing.card)) as! [String: Any]
            card["proof"] = Serial.proof(pair, pc.id, pc.key.publicKey.x963Representation, pc.sync.publicKey.x963Representation).base64EncodedString()
            bucket.files["\(pc.id).passrat-pc"] = try JSONSerialization.data(withJSONObject: card)
        }
        bucket.files["used-\(serial.id).json"] = Data(#"{"device":"\#(pc.id)","at":1}"#.utf8)
        for _ in 0..<4 { try step(Data(count: 32)); m.sharing.sync() }
        XCTAssertEqual(m.sharing.state.serials.map(\.used), [true])
        XCTAssertNil(m.sharing.state.serials[0].number, "a PC without the serial key gets no number")
        XCTAssertTrue(m.sharing.state.found.isEmpty, "and is never offered as an own Mac")
        XCTAssertFalse(m.sharing.state.looking)
        for _ in 0..<4 { try step(serial.pair); m.sharing.sync() }
        let number = try XCTUnwrap(m.sharing.state.serials[0].number)
        XCTAssertEqual(number, pc.pairing.matches[0].number)
        XCTAssertTrue(m.vault.people.isEmpty)
        XCTAssertThrowsError(try m.sharing.approve(serial: serial.id, number: "000 0000", context: ok))
        try m.sharing.approve(serial: serial.id, number: number, context: ok)
        XCTAssertEqual(m.vault.people.map(\.name), ["Sam"]); XCTAssertTrue(m.sharing.state.serials.isEmpty)
        m.sharing.sync()
        XCTAssertNil(bucket.files[mine])
        let got = try XCTUnwrap(pc.inbox(bucket, from: m.sharing.me))
        XCTAssertEqual(try pc.values(got), ["dev/K=v"])
        XCTAssertEqual(got.files?.map(\.name).sorted(), ["shared.p12", "single"])
        XCTAssertEqual(got.projects?.first { $0.id == home.id }?.environments, [])
        // The PC opens a file with what it got.
        let item = got.files!.first { $0.id == shared }!, seal = item.seals[pc.id]!
        let key = Data(base64Encoded: try pc.key.open(encapsulatedKey: seal.encapsulatedKey, ciphertext: seal.ciphertext, binding: item.binding, context: ok))!
        XCTAssertEqual(try AES.GCM.open(.init(combined: bucket.files["\(shared).passrat-file"]!), using: SymmetricKey(data: key), authenticating: Data("passrat-file-v1 \(shared)".utf8)), made)
        if let out = ProcessInfo.processInfo.environment["PASSRAT_FILE"] {
            let small = Data("made-up file\n".utf8), fileKey = SymmetricKey(size: .bits256), id = UUID().uuidString.lowercased()
            let box = try AES.GCM.seal(small, using: fileKey, authenticating: Data("passrat-file-v1 \(id)".utf8)).combined!
            let one = SealedFile(id: id, project: work.id, name: "notes.txt", size: small.count, hash: Data(SHA256.hash(data: box)), savedOn: "Pro", savedAt: Date(), seals: [:])
            let sealed = try Vault.seal(fileKey.withUnsafeBytes { Data($0) }.base64EncodedString(), one, pc.key.publicKey)
            var done = one; done.seals = [pc.id: sealed]
            let example: [String: Any] = ["item": try JSONSerialization.jsonObject(with: JSONEncoder().encode(done)), "device": pc.id, "sealingPrivate": pc.key.key.rawRepresentation.base64EncodedString(),
                                          "binding": one.binding.base64EncodedString(), "content": box.base64EncodedString(), "plain": small.base64EncodedString()]
            try JSONSerialization.data(withJSONObject: example, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: out))
        }

        try m.sharing.remove(person: pc.id)
        XCTAssertNil(bucket.files["serial-\(serial.id).json"]); XCTAssertNil(bucket.files["\(pc.id).passrat-pc"]); XCTAssertNil(try pc.inbox(bucket, from: m.sharing.me))
        XCTAssertTrue(m.vault.files(project: work.id)[0].exposed)
    }

    func testCancelledAndOldSerials() throws {
        let m = try mac("Pro")
        _ = try m.sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
        try m.sharing.setWorker("w.example.com")
        let one = Serial(try m.sharing.makeSerial(name: "Sam", shared: [], edits: false))!
        try m.sharing.cancelSerial(id: one.id)
        XCTAssertTrue(m.sharing.state.serials.isEmpty)
        _ = try m.sharing.makeSerial(name: "Sam", shared: [], edits: false, lasts: -1)
        m.sharing.sync()
        XCTAssertTrue(m.sharing.state.serials.isEmpty)
        XCTAssertFalse(bucket.files.keys.contains { $0.hasPrefix("serial-") })
        let two = Serial(try m.sharing.makeSerial(name: "Sam", shared: [], edits: false))!
        m.sharing.sync()
        XCTAssertEqual(m.sharing.state.serials.count, 1)
        bucket.files["serial-\(two.id).json"] = nil
        m.sharing.sync()
        XCTAssertTrue(m.sharing.state.serials.isEmpty, "cancelled on the admin page")
    }
}
