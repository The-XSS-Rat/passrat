import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// A shared place that fails, holds junk or has files of someone else.
final class SharingEdgeTests: XCTestCase {
    /// Changes or refuses only some files.
    private final class OddStore: SyncStore {
        let inside = MemoryStore()
        var spoils = "nothing", refuses = "nothing"
        func names() throws -> [String] { try inside.names() }
        func read(_ name: String) throws -> Data? { try inside.read(name).map { name.hasSuffix(spoils) ? Data($0.reversed()) : $0 } }
        func write(_ name: String, _ data: Data) throws { if name.hasSuffix(refuses) { throw StoreProblem.refused }; try inside.write(name, data) }
        func delete(_ name: String) throws { try inside.delete(name) }
        func has(_ name: String) throws -> Bool { try inside.has(name) }
    }

    var root: URL!
    let ok = LAContext(), place = R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!
    var folder: URL { root.appendingPathComponent("cloud") }
    private let bucket = OddStore()
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func mac(_ name: String = "Pro", _ settings: Sharing.Settings? = nil) throws -> (vault: Vault, sharing: Sharing) {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let settings { try JSONEncoder().encode(settings).write(to: dir.appendingPathComponent("sharing.json")) }
        let vault = try Vault(directory: dir, key: SoftKey(), name: name)
        return (vault, Sharing(vault: vault, directory: dir, syncKey: P256.KeyAgreement.PrivateKey()) { _ in self.bucket })
    }
    private func inCloud() throws -> (vault: Vault, sharing: Sharing) {
        let (vault, sharing) = try mac()
        _ = try sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)
        return (vault, sharing)
    }
    private func expect<T, P: Error & Equatable>(_ problem: P, _ work: @autoclosure () throws -> T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try work(), file: file, line: line) { XCTAssertEqual($0 as? P, problem, file: file, line: line) }
    }

    func testNothingToDoWhenOff() throws {
        let (vault, sharing) = try mac(); try vault.save(site: "one.example", username: "rat", password: "1")
        try sharing.stop(); try sharing.setLeaveOut(["x"]); try sharing.moveFromCloud(to: folder, tidy: true); try sharing.remove(mac: "none"); sharing.sync()
        XCTAssertFalse(sharing.state.isOn); XCTAssertNil(sharing.place); XCTAssertEqual(vault.list().count, 1); XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        expect(StoreProblem.unreachable, try sharing.share(in: nil)); expect(StoreProblem.needsCloud, try sharing.setWorker("worker.example"))
        expect(PassRatError.notFound, try sharing.edit(person: "none", name: "PC", shared: [], edits: false, context: ok))
        // Someone who isn't in the shared place now, for example from an old window.
        let stranger = Sharing.Found(mac: Mac(id: "x", name: "PC", publicKey: Data(), syncKey: Data()), number: "123 456"); XCTAssertEqual(stranger.id, "x123 456")
        expect(PassRatError.notPaired, try sharing.approve(stranger, context: ok)); expect(PassRatError.notPaired, try sharing.approve(stranger, name: "PC", shared: [], context: ok))
    }

    func testNoKeyForTheBucket() throws {
        let (vault, sharing) = try mac("Pro", Sharing.Settings(home: .cloud)); sharing.sync(); XCTAssertEqual(sharing.state.problem, StoreProblem.noKey.localizedDescription)
        try JSONEncoder().encode(Sharing.Settings(cloud: place, home: .cloud)).write(to: sharing.settingsURL)
        let other = Sharing(vault: vault, directory: root.appendingPathComponent("Pro"), syncKey: P256.KeyAgreement.PrivateKey()); XCTAssertEqual(other.place, place)
        other.sync(); XCTAssertEqual(other.state.problem, StoreProblem.noKey.localizedDescription)
    }

    func testFolderThatIsGone() throws {
        let (vault, sharing) = try mac(); try sharing.share(in: folder); XCTAssertNil(sharing.state.problem)
        try FileManager.default.removeItem(at: folder); try Data("a file".utf8).write(to: folder)
        sharing.sync(); XCTAssertEqual(sharing.state.problem?.contains("shared folder can't be used"), true); XCTAssertTrue(sharing.state.isOn)
        // Changes from a device only come through R2.
        let key = SoftKey().publicKey.x963Representation, id = UUID().uuidString.lowercased()
        try vault.setPerson(id: id, name: "iPhone", publicKey: key, syncKey: key, shared: [Sharing.logins], edits: true, context: ok)
        try FileManager.default.removeItem(at: folder); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); try Data("junk".utf8).write(to: folder.appendingPathComponent("\(id).passrat-changes"))
        sharing.sync(); XCTAssertNil(sharing.state.problem); try sharing.remove(person: id); XCTAssertEqual(vault.people, [])
    }

    /// The real store, against a made-up bucket on this Mac.
    func testRealStoreIsTriedFirst() throws {
        let made = MadeUpBucket(), server = try LocalServer(made.answer); defer { server.stop() }
        let there = R2Place(endpoint: server.url, bucket: "passrat"), store = R2Store(place: there, key: R2Key(id: "made-up", secret: "made-up")), (vault, sharing) = try mac()
        try vault.save(site: "one.example", username: "rat", password: "1"); made.broken = true
        expect(StoreProblem.notArrived, try sharing.moveToCloud(there, store: store, leaveOut: [], tidy: false)); XCTAssertFalse(sharing.state.isOn)
        made.broken = false; XCTAssertEqual(try sharing.moveToCloud(there, store: store, leaveOut: [], tidy: false).logins, 1); XCTAssertEqual(sharing.place, there)
        // Another key for the same bucket.
        made.broken = true; expect(StoreProblem.notArrived, try sharing.useCloud(R2Store(place: there, key: R2Key(id: "other", secret: "made-up"))))
        made.broken = false; try sharing.useCloud(R2Store(place: there, key: R2Key(id: "other", secret: "made-up"))); XCTAssertNil(sharing.state.problem)
        XCTAssertEqual(server.requests.last?.headers["authorization"]?.contains("Credential=other/"), true)
    }

    func testFilesThatAreNotComplete() throws {
        let (vault, sharing) = try mac(), project = try vault.addProject(name: "Shop"), id = try vault.addFile(Data("made-up".utf8), name: "x.txt", project: project.id)
        // What comes back from the bucket is something else, so nothing is switched.
        bucket.spoils = ".passrat-file"
        expect(StoreProblem.notArrived, try sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false)); XCTAssertFalse(sharing.state.isOn); XCTAssertNil(bucket.inside.files["\(id).passrat-file"])
        // The content is still on another Mac. It moves later, but nothing leaves the bucket before it is here.
        bucket.spoils = "nothing"; try FileManager.default.removeItem(at: vault.contentURL(id))
        XCTAssertEqual(try sharing.moveToCloud(place, store: bucket, leaveOut: [], tidy: false).files, 1); XCTAssertNil(bucket.inside.files["\(id).passrat-file"])
        expect(StoreProblem.filesMissing, try sharing.moveFromCloud(to: nil, tidy: true)); XCTAssertEqual(sharing.state.home, .cloud)
    }

    func testCardsThatAreRefused() throws {
        let (_, sharing) = try inCloud(); XCTAssertTrue(sharing.state.looking)
        let id = UUID().uuidString.lowercased()
        for (name, card) in [(id, Card(id: id, name: "a\nb")), (id, Card(id: id, name: "")), (id, Card(id: UUID().uuidString.lowercased(), name: "Mac")), ("odd", Card(id: "odd", name: "Mac"))] {
            bucket.inside.files["\(name).passrat-mac"] = try JSONEncoder().encode(card); sharing.sync(); XCTAssertNil(sharing.state.problem)
            let mine = try JSONDecoder().decode(Card.self, from: XCTUnwrap(bucket.inside.files["\(sharing.me.id).passrat-mac"])); XCTAssertTrue(mine.fingerprints.isEmpty, "no answer to \(name)")
            bucket.inside.files["\(name).passrat-mac"] = nil
        }
        // This Mac's own card can't be written, which the person has to know.
        bucket.inside.files["\(sharing.me.id).passrat-mac"] = nil; bucket.refuses = ".passrat-mac"
        sharing.sync(); XCTAssertEqual(sharing.state.problem, StoreProblem.refused.localizedDescription)
    }

    func testMacFromBeforeSyncKeys() throws {
        let (vault, sharing) = try inCloud(), old = Mac(id: UUID().uuidString.lowercased(), name: "Old", publicKey: SoftKey().publicKey.x963Representation, syncKey: nil)
        try vault.approve([old], context: ok)
        bucket.inside.files["\(old.id)_\(sharing.me.id).passrat-sync"] = try AES.GCM.seal(Data("made-up".utf8), using: SymmetricKey(size: .bits256)).combined!
        sharing.sync(); XCTAssertNil(sharing.state.problem); XCTAssertEqual(sharing.state.waitingFor.map(\.id), [old.id], "it isn't linked until it has one")
        XCTAssertNil(bucket.inside.files["\(sharing.me.id)_\(old.id).passrat-sync"])
    }

    // MARK: Links and serial keys

    func testSerialsWithATypo() {
        let serial = Serial(random: Data(count: 16), host: "worker.example"), text = serial.text; XCTAssertEqual(Serial(text), serial)
        var letters = Array(text.dropFirst(4).prefix(35)).filter { $0 != "-" }; letters[25] = "3"
        for bad in [text.replacingOccurrences(of: "PR1-0", with: "PR1-"), text.replacingOccurrences(of: "PR1-0", with: "PR1-U"), "PR1-\(String(letters))@worker.example", text.replacingOccurrences(of: "PR1", with: "PR2")] { XCTAssertNil(Serial(bad), bad) }
        XCTAssertEqual(WorkerAddress.host(" https://Worker.example// "), "worker.example"); XCTAssertNil(WorkerAddress.host("worker.example/path"))
    }

    func testLinksThatDoNotArrive() throws {
        let (_, sharing) = try inCloud(); try sharing.setWorker("worker.example")
        expect(StoreProblem.emptyLink, try sharing.makeLink(.text(""), label: "x", lasts: 60)); expect(PassRatError.fileTooLarge, try sharing.makeLink(.file(name: "x", data: Data(count: Vault.largestFile + 1)), label: "x", lasts: 60))
        XCTAssertEqual(try sharing.links(), [])
        bucket.spoils = ".bin"; expect(StoreProblem.notArrived, try sharing.makeLink(.text("made-up"), label: "half", lasts: 60)); bucket.spoils = "nothing"
        XCTAssertFalse(bucket.inside.files.keys.contains { $0.hasPrefix("link-") && $0.hasSuffix(".json") }, "it can't be opened")
        let half = try XCTUnwrap(sharing.links().first); XCTAssertEqual(half.label, "half")
        try sharing.cancelLink(id: "none"); try sharing.cancelLink(id: half.id); XCTAssertFalse(bucket.inside.files.keys.contains { $0.hasPrefix("link-") })
        // Someone opened it just before it was cancelled.
        _ = try sharing.makeLink(.text("made-up"), label: "opened", lasts: 60); let link = try XCTUnwrap(sharing.links().first)
        bucket.inside.files["opened-\(link.id).json"] = Data(#"{"at":1000}"#.utf8); try sharing.cancelLink(id: link.id)
        let after = try XCTUnwrap(sharing.links().first); XCTAssertEqual(after.opened, Date(timeIntervalSince1970: 1000)); XCTAssertFalse(after.cancelled)
    }

    func testSerialsAndCuttingOff() throws {
        let (_, sharing) = try inCloud(); try sharing.setWorker("worker.example")
        expect(PassRatError.badPersonName, try sharing.makeSerial(name: " ", shared: [], edits: false))
        _ = try sharing.makeSerial(name: "PC", shared: [], edits: false); try sharing.cancelSerial(id: "none"); XCTAssertEqual(sharing.state.serials.map(\.name), ["PC"])
        for (name, device) in [("a", "gone"), ("b", "stays")] { bucket.inside.files["used-\(name).json"] = Data(#"{"device":"\#(device)"}"#.utf8); bucket.inside.files["serial-\(name).json"] = Data("{}".utf8) }
        try sharing.cutOff("gone")
        XCTAssertNil(bucket.inside.files["used-a.json"]); XCTAssertNil(bucket.inside.files["serial-a.json"]); XCTAssertNotNil(bucket.inside.files["used-b.json"]); XCTAssertNotNil(bucket.inside.files["serial-b.json"])
    }
}

/// A device that joined, or is joining, when something isn't as it should be.
final class MemberEdgeTests: MemberCase {
    private let ownerSync = P256.KeyAgreement.PrivateKey()
    private var memberFile: URL { root.appendingPathComponent("phone/member.json") }
    /// Like `mac`, with a sync key the test can use to write as this Mac.
    private func owner() throws -> (vault: Vault, sharing: Sharing) {
        let dir = root.appendingPathComponent("Pro")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vault = try Vault(directory: dir, key: SoftKey(), name: "Pro"), sharing = Sharing(vault: vault, directory: dir, syncKey: ownerSync) { _ in self.bucket }
        _ = try sharing.moveToCloud(R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!, store: bucket, leaveOut: [], tidy: false)
        try sharing.setWorker("worker.example")
        return (vault, sharing)
    }
    private func write(_ shared: Vault.Shared, from sharing: Sharing) throws {
        let device = line.token!.device, key = try ownerSync.sharedSecretFromKeyAgreement(with: syncKey.publicKey).hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("passrat-sharing-v2".utf8), outputByteCount: 32)
        bucket.files["\(sharing.me.id)_\(device).passrat-sync"] = try AES.GCM.seal(JSONEncoder().encode(shared), using: key, authenticating: Data("\(sharing.me.id)>\(device)".utf8)).combined!
    }
    private func edit(_ work: (inout [String: Any]) -> Void) throws {
        var all = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: memberFile)) as? [String: Any]); work(&all)
        try JSONSerialization.data(withJSONObject: all).write(to: memberFile)
    }
    private func expect(_ problem: MemberProblem, _ work: @autoclosure () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try work(), file: file, line: line) { XCTAssertEqual($0 as? MemberProblem, problem, file: file, line: line) }
    }

    func testNotJoinedOrJoinedAlready() throws {
        let (vault, sharing) = try owner(), phone = try phone(); try vault.save(site: "one.example", username: "rat", password: "1")
        try phone.sync(); XCTAssertEqual(phone.state, .none); XCTAssertEqual(line.reads, 0)
        try join(phone, sharing, [Sharing.logins]); XCTAssertEqual(phone.state, .joined)
        expect(.already, try phone.join(sharing.makeSerial(name: "Again", shared: [], edits: false))); XCTAssertEqual(try passwords(phone), ["https://one.example 1"])
        tokens.token = nil; expect(.keychain, try phone.sync()); XCTAssertEqual(try passwords(phone), ["https://one.example 1"], "nothing is lost")
    }

    func testSerialCancelledWhileJoining() throws {
        let (vault, sharing) = try owner(), phone = try phone(); try phone.join(sharing.makeSerial(name: "My iPhone", shared: [], edits: false))
        for _ in 0..<6 { sharing.sync(); try phone.sync() }
        let device = line.token!.device; XCTAssertNotNil(bucket.files["\(device).passrat-pc"])
        try sharing.cancelSerial(id: XCTUnwrap(sharing.state.serials.first).id)
        XCTAssertFalse(bucket.files.keys.contains { $0.contains(device) || $0.hasPrefix("serial-") || $0.hasPrefix("used-") }); XCTAssertEqual(vault.people, [])
        expect(.cutOff, try phone.sync()); XCTAssertEqual(phone.state, .cutOff)
    }

    func testFilesThatAreNotFromTheOwner() throws {
        let (vault, sharing) = try owner(), phone = try phone(); try vault.save(site: "one.example", username: "rat", password: "1")
        try join(phone, sharing, [Sharing.logins]); let name = "\(sharing.me.id)_\(line.token!.device).passrat-sync"
        for junk in [Data("junk".utf8), try AES.GCM.seal(Data("made-up".utf8), using: SymmetricKey(size: .bits256)).combined!] {
            bucket.files[name] = junk; try phone.sync(); XCTAssertEqual(try passwords(phone), ["https://one.example 1"])
        }
        // A newer PassRat on the Mac.
        try write(Vault.Shared(logins: [], retired: [], kind: "member", format: 2, at: Date()), from: sharing)
        expect(.tooNew, try phone.sync()); XCTAssertEqual(try passwords(phone), ["https://one.example 1"])
    }

    func testOwnersMacWithoutASyncKey() throws {
        let (vault, sharing) = try owner(), phone = try phone(); try vault.save(site: "one.example", username: "rat", password: "1")
        try join(phone, sharing, [Sharing.logins])
        let old = Owner(id: UUID().uuidString.lowercased(), publicKey: SoftKey().publicKey.x963Representation, syncKey: nil), me = Owner(id: sharing.me.id, publicKey: sharing.me.publicKey, syncKey: sharing.me.syncKey)
        try write(Vault.Shared(logins: [], retired: [], kind: "member", format: 1, owners: [me, old], edits: Edits(grant: "g", logins: true, projects: []), at: Date()), from: sharing)
        try phone.sync()
        bucket.files["\(old.id)_\(line.token!.device).passrat-sync"] = try AES.GCM.seal(Data("made-up".utf8), using: SymmetricKey(size: .bits256)).combined!
        try phone.vault.sendLogin(site: "two.example", username: "rat", password: "2"); try phone.sync()
        let sent = try JSONDecoder().decode(ChangeFile.self, from: XCTUnwrap(bucket.files["\(line.token!.device).passrat-changes"])); XCTAssertEqual(Array(sent.boxes.keys), [me.id], "nothing can be encrypted for the old one")
    }

    func testJoiningWithADamagedFile() throws {
        let (_, sharing) = try owner(); var phone = try phone()
        try phone.join(sharing.makeSerial(name: "My iPhone", shared: [], edits: false))
        let good = try Data(contentsOf: memberFile)
        try edit { $0["pair"] = nil }; phone = try self.phone(); let before = bucket.files["\(line.token!.device).passrat-pc"]
        for _ in 0..<3 { sharing.sync(); try phone.sync() }
        XCTAssertEqual(phone.state, .joining(number: nil)); XCTAssertEqual(bucket.files["\(line.token!.device).passrat-pc"], before)
        // The Mac that was checked before now has other keys.
        try good.write(to: memberFile); phone = try self.phone()
        for _ in 0..<6 { sharing.sync(); try phone.sync() }
        try edit { file in var first = file["first"] as! [String: Any]; first["publicKey"] = SoftKey().publicKey.x963Representation.base64EncodedString(); file["first"] = first }
        phone = try self.phone()
        XCTAssertThrowsError(try { for _ in 0..<6 { sharing.sync(); try phone.sync() } }()) { XCTAssertEqual($0 as? MemberProblem, .wrongOwner) }
        XCTAssertEqual(phone.state, .none); XCTAssertNil(tokens.token)
    }
}
