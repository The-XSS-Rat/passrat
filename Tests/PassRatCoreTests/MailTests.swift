import CryptoKit
import XCTest
@testable import PassRatCore

final class MailTests: XCTestCase {
    /// A bucket in memory that counts what is fetched.
    private final class Bucket: SyncStore {
        var files: [String: Data] = [:], reads: [String] = [], problem: Error?
        /// Files that are in the list, but gone when they are fetched.
        var gone: Set<String> = []
        /// A write that fails, though the file arrived.
        var lost: Error?
        var stuck = false
        /// How often anything was asked, and what was deleted.
        var asked = 0, deleted: [String] = []
        func names() throws -> [String] { asked += 1; if let problem { throw problem }; return Array(files.keys) }
        func read(_ name: String) throws -> Data? { asked += 1; reads.append(name); return gone.contains(name) ? nil : files[name] }
        func write(_ name: String, _ data: Data) throws { if let problem { throw problem }; files[name] = data; if let lost { throw lost } }
        func delete(_ name: String) throws { if let problem { throw problem }; if stuck { throw StoreProblem.unreachable }; files[name] = nil; deleted.append(name) }
        func has(_ name: String) throws -> Bool { files[name] != nil }
    }
    /// Where the private key is, in place of the Keychain.
    private final class Place { var key: Data?; var stuck = false }
    private struct Example: Decodable {
        struct Content: Decodable { let at: Double; let from, to, subject, text: String; let links, attachments: [String] }
        let privateKey, box: Data; let id: String; let mail: Content
    }
    /// What the Worker reads.
    private struct Keys: Codable { struct Device: Codable, Equatable { let id: String; let key: Data }; let key: Data; let devices: [Device] }
    private func keys() throws -> Keys { try JSONDecoder().decode(Keys.self, from: XCTUnwrap(bucket.files["mail-key.json"])) }
    private func reader(_ id: String) -> Mailbox.Reader { Mailbox.Reader(id: id, key: P256.KeyAgreement.PrivateKey().publicKey.x963Representation) }

    private var root: URL!, place: Place!, bucket: Bucket!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); place = Place(); bucket = Bucket()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func mailbox() -> Mailbox { Mailbox(directory: root, load: { [place] in place!.key }, save: { [place] in place!.key = $0 }, delete: { [place] in if !place!.stuck { place!.key = nil } }) }
    private func id(_ number: Int) -> String { String(format: "%032x", number) }
    private func file(_ number: Int) -> String { "mail-\(id(number)).bin" }

    /// What the Worker does. `testReadsWhatTheWorkerMade` checks that against the real one.
    private func seal(_ subject: String, at: Int, id: String, for theirs: P256.KeyAgreement.PublicKey) throws -> Data {
        let own = P256.KeyAgreement.PrivateKey(), ours = own.publicKey.x963Representation
        let key = try own.sharedSecretFromKeyAgreement(with: theirs).hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("passrat-mail-v1".utf8) + ours + theirs.x963Representation, outputByteCount: 32)
        let text = try JSONSerialization.data(withJSONObject: ["at": at, "from": "a@lab.example", "to": "registers@hackxpert.com", "subject": subject, "text": "Made up", "links": [String](), "attachments": [String]()] as [String: Any])
        return ours + (try AES.GCM.seal(text, using: key, authenticating: Data("passrat-mail-v1 \(id)".utf8)).combined!)
    }
    private func put(_ number: Int, _ subject: String, at: Int) throws {
        let mine = try P256.KeyAgreement.PrivateKey(rawRepresentation: XCTUnwrap(place.key)).publicKey
        bucket.files[file(number)] = try seal(subject, at: at, id: id(number), for: mine)
    }

    /// `npm test` in worker/ makes the file.
    func testReadsWhatTheWorkerMade() throws {
        let example = try JSONDecoder().decode(Example.self, from: Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("mail-example.json")))
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: example.privateKey), mail = try XCTUnwrap(try Mailbox.open(example.box, id: example.id, with: key)), there = example.mail
        XCTAssertEqual(mail, Mail(id: example.id, at: Date(timeIntervalSince1970: there.at), from: there.from, to: there.to, subject: there.subject, text: there.text, links: there.links, attachments: there.attachments))
        XCTAssertFalse(mail.subject.isEmpty)
        // Anything else opens to nothing.
        for place in [0, 1, 40, 65, 77, example.box.count - 1] { var box = example.box; box[place] ^= 1; XCTAssertNil(try Mailbox.open(box, id: example.id, with: key), "byte \(place)") }
        XCTAssertNil(try Mailbox.open(example.box, id: id(1), with: key), "moved to another name")
        XCTAssertNil(try Mailbox.open(example.box, id: example.id, with: P256.KeyAgreement.PrivateKey()), "for another Mac")
        for count in [0, 10, 65, 80, 92] { XCTAssertNil(try Mailbox.open(Data(example.box.prefix(count)), id: example.id, with: key), "\(count) bytes") }
    }

    func testTurningOnGivesTheWorkerTheKey() throws {
        let mailbox = mailbox(); XCTAssertFalse(mailbox.isOn); XCTAssertTrue(try mailbox.mails(store: bucket).isEmpty)
        try mailbox.turnOn(store: bucket); XCTAssertTrue(mailbox.isOn)
        let saved = try P256.KeyAgreement.PrivateKey(rawRepresentation: XCTUnwrap(place.key)), left = try keys()
        XCTAssertEqual(left.key, saved.publicKey.x963Representation); XCTAssertEqual(left.key.count, 65); XCTAssertEqual(left.devices, [])
        // Once more keeps the key, or the mails that wait could never be opened.
        try mailbox.turnOn(store: bucket); XCTAssertEqual(place.key, saved.rawRepresentation)
        XCTAssertTrue(self.mailbox().isOn, "also after a restart")
    }

    func testStaysOffWhenTheKeyCanNotBeKeptOrSent() throws {
        let mailbox = mailbox(); func fails() { XCTAssertThrowsError(try mailbox.turnOn(store: bucket)) { XCTAssertEqual($0 as? StoreProblem, .unreachable) }; XCTAssertFalse(mailbox.isOn); XCTAssertFalse(self.mailbox().isOn) }
        // The write arrived all the same: the public key goes, and then the private one.
        bucket.lost = StoreProblem.unreachable; fails(); XCTAssertTrue(bucket.files.isEmpty); XCTAssertNil(place.key)
        // The public key can't be deleted, so the private one stays, or the mails that come in could never be opened.
        bucket.stuck = true; fails(); XCTAssertNotNil(bucket.files["mail-key.json"]); let left = try XCTUnwrap(place.key); try put(1, "Meanwhile", at: 100)
        bucket.lost = nil; bucket.stuck = false; try mailbox.turnOn(store: bucket); XCTAssertEqual(place.key, left, "the same key once more"); XCTAssertEqual(try mailbox.mails(store: bucket).map(\.subject), ["Meanwhile"])
        try mailbox.turnOff { bucket }
        // Nothing gets there at all.
        bucket.problem = StoreProblem.unreachable; fails(); XCTAssertNotNil(place.key)
        bucket.problem = nil; place.key = nil
        let locked = Mailbox(directory: root, load: { nil }, save: { _ in throw StoreProblem.keychain }, delete: {})
        XCTAssertThrowsError(try locked.turnOn(store: bucket)); XCTAssertFalse(locked.isOn); XCTAssertTrue(bucket.files.isEmpty, "the Worker takes nothing in")
        // That it is on can't be saved.
        try FileManager.default.removeItem(at: root); XCTAssertThrowsError(try mailbox.turnOn(store: bucket)); XCTAssertFalse(mailbox.isOn); XCTAssertTrue(bucket.files.isEmpty); XCTAssertNil(place.key)
    }

    func testListsTheNewestFirstAndFetchesEachOnce() throws {
        let mailbox = mailbox(); try mailbox.turnOn(store: bucket)
        try put(1, "First", at: 100); try put(2, "Third", at: 300); try put(3, "Second", at: 200)
        bucket.files[file(4)] = Data(repeating: 7, count: 300) // damaged
        bucket.files[file(5)] = try seal("Not for this Mac", at: 400, id: id(5), for: P256.KeyAgreement.PrivateKey().publicKey)
        bucket.files[file(6)] = Data([1]); bucket.gone = [file(6)] // deleted in the meantime
        for name in ["mail-x.bin", "mail-\(id(7)).txt", "\(id(8)).bin", "ask-made-up.bin"] { bucket.files[name] = Data([1]) }
        XCTAssertEqual(try mailbox.mails(store: bucket).map(\.subject), ["Third", "Second", "First"])
        XCTAssertEqual(bucket.reads.sorted(), (1...6).map(file))
        bucket.reads = []; try put(9, "Fourth", at: 400); bucket.files[file(1)] = nil; bucket.files[file(6)] = nil
        XCTAssertEqual(try mailbox.mails(store: bucket).map(\.subject), ["Fourth", "Third", "Second"]); XCTAssertEqual(bucket.reads, [file(9)], "the others were read before")
        try mailbox.delete(id: id(2), store: bucket); XCTAssertNil(bucket.files[file(2)]); XCTAssertEqual(try mailbox.mails(store: bucket).map(\.subject), ["Fourth", "Second"])
    }

    func testListsAtMostFiveHundred() throws {
        let mailbox = mailbox(); try mailbox.turnOn(store: bucket)
        for number in 1...501 { try put(number, "\(number)", at: number) }
        let mails = try mailbox.mails(store: bucket); XCTAssertEqual(mails.count, 500); XCTAssertEqual(mails.first?.subject, "501"); XCTAssertEqual(mails.last?.subject, "2")
    }

    func testTurningOffLeavesNothing() throws {
        let mailbox = mailbox(); try mailbox.turnOn(store: bucket); try mailbox.setProjects(["shop"]); try put(1, "First", at: 100); bucket.files["mail-damaged.bin"] = Data([1]); bucket.files["mail-\(id(1))-phone.bin"] = Data([1]); bucket.files["other.json"] = Data([1])
        try mailbox.turnOff { bucket }
        XCTAssertEqual(Array(bucket.files.keys), ["other.json"]); XCTAssertNil(place.key); XCTAssertFalse(mailbox.isOn); XCTAssertTrue(mailbox.projects.isEmpty); XCTAssertTrue(try mailbox.mails(store: bucket).isEmpty)
        XCTAssertFalse(self.mailbox().isOn); XCTAssertTrue(self.mailbox().projects.isEmpty, "also after a restart")
    }

    /// The vault left the bucket, or the bucket can't be reached.
    func testTurnsOffWithoutTheBucket() throws {
        let bucket = bucket!
        for place in [{ throw StoreProblem.needsCloud }, { bucket.problem = StoreProblem.unreachable; return bucket }] as [() throws -> SyncStore] {
            bucket.problem = nil; let mailbox = mailbox(); try mailbox.turnOn(store: bucket); try mailbox.setProjects(["shop"]); try put(1, "First", at: 100)
            XCTAssertThrowsError(try mailbox.turnOff(store: place)) { XCTAssertEqual($0 as? MailboxProblem, .stillInBucket); XCTAssertTrue($0.localizedDescription.contains("still in the bucket")) }
            for mailbox in [mailbox, self.mailbox()] { XCTAssertFalse(mailbox.isOn); XCTAssertTrue(mailbox.projects.isEmpty) }
            XCTAssertNil(self.place.key); XCTAssertNotNil(bucket.files["mail-key.json"]); XCTAssertNotNil(bucket.files[file(1)])
        }
    }

    func testAKeyThatStaysDoesNotTurnItOn() throws {
        let mailbox = mailbox(); try mailbox.turnOn(store: bucket); place.stuck = true; try mailbox.turnOff { bucket }
        XCTAssertNotNil(place.key); XCTAssertFalse(mailbox.isOn); XCTAssertFalse(self.mailbox().isOn, "after a restart")
    }

    func testOnlyAgentsWithATickedProjectMayRead() throws {
        let mailbox = mailbox(); var agent = Agent(id: "a", name: "Helper", logins: false); agent.grants = ["shop": ["dev"]]
        try mailbox.setProjects(["shop"]); XCTAssertFalse(mailbox.mayRead(agent), "it is off")
        try mailbox.turnOn(store: bucket); XCTAssertTrue(mailbox.mayRead(agent))
        try mailbox.setProjects([]); XCTAssertFalse(mailbox.mayRead(agent)); try mailbox.setProjects(["site"]); XCTAssertFalse(mailbox.mayRead(agent))
        agent.grants["site"] = ["prod"]; XCTAssertTrue(mailbox.mayRead(agent)); agent.grants = [:]; XCTAssertFalse(mailbox.mayRead(agent))
        agent.grants["site"] = []; XCTAssertFalse(mailbox.mayRead(agent), "no environment at all")
        XCTAssertEqual(self.mailbox().projects, ["site"], "after a restart")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("mailbox.json").path)[.posixPermissions] as? Int, 0o600)
        // A list that can't be saved doesn't count.
        try FileManager.default.removeItem(at: root); XCTAssertThrowsError(try mailbox.setProjects(["shop"])); XCTAssertEqual(mailbox.projects, ["site"])
    }

    // MARK: Devices that read along

    func testTheWorkerGetsTheListOfDevices() throws {
        let first = mailbox(), phone = reader("phone"), other = reader("other"); XCTAssertFalse(try first.share(with: [phone]) { bucket }, "it is off"); XCTAssertEqual(bucket.asked, 0)
        try first.turnOn(store: bucket, readers: [phone]); XCTAssertEqual(try keys().devices, [.init(id: "phone", key: phone.key)]); XCTAssertEqual(first.readers, [phone])
        // Nothing changed, also after a restart: no network.
        for mailbox in [first, self.mailbox()] { XCTAssertFalse(try mailbox.share(with: [phone]) { XCTFail("asked for the bucket"); return bucket }) }
        let mine = try keys().key; XCTAssertTrue(try first.share(with: [other, phone]) { bucket }); XCTAssertEqual(try keys().devices.map(\.id), ["other", "phone"]); XCTAssertEqual(try keys().key, mine)
        // Ticking a project keeps the list, and turning it off drops it.
        try first.setProjects(["shop"]); XCTAssertEqual(self.mailbox().readers, [other, phone]); try first.turnOff { bucket }; XCTAssertEqual(first.readers, [])
    }

    func testADeviceOffTheListLosesItsCopies() throws {
        let mailbox = mailbox(), phone = reader("phone"), other = reader("other"); try mailbox.turnOn(store: bucket, readers: [other, phone]); try put(1, "First", at: 100)
        let copies = ["other", "phone"].map { "mail-\(id(1))-\($0).bin" }; for name in copies { bucket.files[name] = Data([1]) }
        // The list arrives, but the copy stays, so all of it is done again later.
        bucket.stuck = true; XCTAssertThrowsError(try mailbox.share(with: [other]) { bucket }); XCTAssertEqual(mailbox.readers, [other, phone]); XCTAssertNotNil(bucket.files[copies[1]])
        bucket.stuck = false; bucket.problem = StoreProblem.unreachable; XCTAssertThrowsError(try mailbox.share(with: [other]) { throw StoreProblem.needsCloud })
        bucket.problem = nil; XCTAssertTrue(try mailbox.share(with: [other]) { bucket }); XCTAssertEqual(bucket.deleted, [copies[1]]); XCTAssertEqual(try keys().devices.map(\.id), ["other"]); XCTAssertNotNil(bucket.files[file(1)])
    }

    /// Before there was a list, `mailbox.json` had none, and the Worker's file neither.
    func testAnInboxFromBeforeGetsAList() throws {
        try mailbox().turnOn(store: bucket); let key = try keys().key
        try Data(#"{"on":true,"projects":["shop"]}"#.utf8).write(to: root.appendingPathComponent("mailbox.json")); bucket.files["mail-key.json"] = try JSONEncoder().encode(["key": key])
        let mailbox = mailbox(); XCTAssertTrue(mailbox.isOn); XCTAssertEqual(mailbox.readers, []); XCTAssertTrue(try mailbox.share(with: []) { bucket }); XCTAssertEqual(try keys().devices, []); XCTAssertEqual(mailbox.projects, ["shop"])
        XCTAssertFalse(try mailbox.share(with: []) { bucket })
    }

    func testTheListOfAnotherMacIsLeftAlone() throws {
        let mailbox = mailbox(), phone = reader("phone"); try mailbox.turnOn(store: bucket); let copy = "mail-\(id(1))-tablet.bin"; bucket.files[copy] = Data([1])
        // Turned on there later, and then off there.
        let theirs = try JSONEncoder().encode(Keys(key: P256.KeyAgreement.PrivateKey().publicKey.x963Representation, devices: []))
        bucket.files["mail-key.json"] = theirs; XCTAssertTrue(try mailbox.share(with: [phone]) { bucket }); XCTAssertEqual(bucket.files["mail-key.json"], theirs); XCTAssertNotNil(bucket.files[copy])
        bucket.files["mail-key.json"] = nil; XCTAssertTrue(try mailbox.share(with: []) { bucket }); XCTAssertNil(bucket.files["mail-key.json"], "it stays off")
    }

    func testDeletingAMailDeletesTheCopies() throws {
        let mailbox = mailbox(); try mailbox.turnOn(store: bucket, readers: [reader("phone")]); try put(1, "First", at: 100); try put(2, "Second", at: 200)
        for number in 1...2 { bucket.files["mail-\(id(number))-phone.bin"] = bucket.files[file(number)] }
        XCTAssertEqual(try mailbox.mails(store: bucket).map(\.subject), ["Second", "First"], "copies aren't mails here"); XCTAssertEqual(bucket.reads.sorted(), [file(1), file(2)])
        // Copies first, so nothing is left behind when it stops halfway.
        try mailbox.delete(id: id(1), store: bucket); XCTAssertEqual(bucket.deleted, ["mail-\(id(1))-phone.bin", file(1)]); XCTAssertNotNil(bucket.files["mail-\(id(2))-phone.bin"])
    }

    /// The Worker reads the list of devices and then writes the copies, so some arrive after the mail or the device is gone.
    func testLateCopiesGoWithTheNextLook() throws {
        let mailbox = mailbox(), phone = reader("phone"); try mailbox.turnOn(store: bucket, readers: [phone]); try put(1, "First", at: 100)
        let good = "mail-\(id(1))-phone.bin", late = ["mail-\(id(1))-tablet.bin", "mail-\(id(2))-phone.bin"]; for name in late + [good] { bucket.files[name] = Data([1]) }
        // The mails still show when it can't be deleted, and the next look does it.
        bucket.stuck = true; XCTAssertEqual(try mailbox.mails(store: bucket).count, 1); XCTAssertEqual(bucket.deleted, []); bucket.stuck = false; bucket.asked = 0
        XCTAssertEqual(try mailbox.mails(store: bucket).count, 1); XCTAssertEqual(bucket.deleted.sorted(), late); XCTAssertEqual(Set(bucket.files.keys), ["mail-key.json", file(1), good]); XCTAssertEqual(bucket.asked, 2, "one list, and the key")
        bucket.asked = 0; _ = try mailbox.mails(store: bucket); XCTAssertEqual(bucket.asked, 1, "nothing late")
        // Another Mac turned it on since, with devices of its own.
        bucket.files[late[0]] = Data([1]); bucket.files["mail-key.json"] = try JSONEncoder().encode(Keys(key: P256.KeyAgreement.PrivateKey().publicKey.x963Representation, devices: [])); _ = try mailbox.mails(store: bucket); XCTAssertNotNil(bucket.files[late[0]])
        // Not before this Mac made a list.
        try Data(#"{"on":true,"projects":[]}"#.utf8).write(to: root.appendingPathComponent("mailbox.json")); bucket.asked = 0; _ = try self.mailbox().mails(store: bucket); XCTAssertEqual(bucket.asked, 2, "the list and the mail"); XCTAssertNotNil(bucket.files[late[0]])
    }

    func testOnlyFiftyDevicesInAFixedOrder() throws {
        let vault = try Vault(directory: root, key: SoftKey(), name: "Pro"), key = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        func person(_ id: String, _ syncKey: Data, _ shared: Set<String> = [Sharing.logins]) -> Person { Person(id: id, name: "Made up", publicKey: key, syncKey: syncKey, shared: shared, changedAt: Date(), changedOn: "Pro", edits: nil) }
        func uuid(_ number: Int) -> String { String(format: "%08x-0000-4000-8000-000000000000", number) }
        try vault.change { $0.people = [person(uuid(0xb), key), person(uuid(0xc), key, [Sharing.noMailbox]), person(uuid(0xa).uppercased(), key)] }
        XCTAssertEqual(vault.mailReaders.map(\.id), [uuid(0xa), uuid(0xb)]); XCTAssertEqual(vault.mailReadersLeftOut, 0); XCTAssertTrue(vault.hasMailPlace())
        // What the Worker skips takes nobody's place.
        let useless = [person("0", key), person(uuid(0), Data(count: 65)), person(uuid(1), Data(key.dropLast()))], many = (100..<152).reversed().map { person(uuid($0), key) }
        try vault.change { $0.people = useless + many }
        XCTAssertEqual(vault.mailReaders.map(\.id), (100..<150).map(uuid)); XCTAssertEqual(vault.mailReadersLeftOut, 2)
        XCTAssertTrue(vault.hasMailPlace(person(uuid(149), key))); XCTAssertFalse(vault.hasMailPlace(person(uuid(150), key))); XCTAssertFalse(vault.hasMailPlace(), "one that is still to come")
        XCTAssertTrue(vault.hasMailPlace(person(uuid(5), key, [Sharing.noMailbox])), "when it is turned on")
    }

    // MARK: On a device

    private struct BrokenKey: SyncKey {
        let publicKey = P256.KeyAgreement.PrivateKey().publicKey
        func sharedSecretFromKeyAgreement(with publicKeyShare: P256.KeyAgreement.PublicKey) throws -> SharedSecret { throw StoreProblem.keychain }
    }
    private let device = "0a1b2c3d-0000-4000-8000-000000000001", chip = P256.KeyAgreement.PrivateKey()
    private var clock = Date(), times: [String: Double] = [:]
    private var folder: URL { root.appendingPathComponent("mails") }
    private func copies() throws -> MailCopies { let copies = MailCopies(directory: root, key: chip) { [unowned self] in clock }; try copies.load(for: device); return copies }
    private func copy(_ number: Int) -> String { "mail-\(id(number))-\(device).bin" }
    /// `uploaded` is what the Worker says in the list.
    private func leave(_ number: Int, _ subject: String, uploaded: Double = 0) throws { bucket.files[copy(number)] = try seal(subject, at: number, id: id(number), for: chip.publicKey); times[copy(number)] = uploaded }
    /// Half a minute after the last time.
    private func fetch(_ copies: MailCopies, _ get: ((String) throws -> Data?)? = nil) throws { clock += 30; try sync(copies, get) }
    private func sync(_ copies: MailCopies, _ get: ((String) throws -> Data?)? = nil) throws {
        bucket.reads = []; try copies.fetch(bucket.files.keys.map { ($0, times[$0] ?? 0) }, for: device) { name in _ = try bucket.read(name); return try get.map { try $0(name) } ?? (bucket.gone.contains(name) ? nil : bucket.files[name]) }
    }
    private func onDisk() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }

    func testADeviceKeepsItsCopiesAsTheyWere() throws {
        let copies = try copies(); try leave(1, "First"); try leave(2, "Second"); bucket.files[copy(3)] = Data(repeating: 7, count: 300) // damaged
        // The Worker lists none of these, but nothing else may be fetched or used in a path.
        for name in ["mail-key.json", file(4), "mail-\(id(5))-other.bin", "mail-../../x-\(device).bin"] { bucket.files[name] = Data([1]) }
        try fetch(copies); XCTAssertEqual(copies.mails.map(\.subject), ["Second", "First"]); XCTAssertEqual(bucket.reads, (1...3).map(copy), "by name")
        let kept = folder.appendingPathComponent(copy(1)); XCTAssertEqual(try Data(contentsOf: kept), bucket.files[copy(1)], "still encrypted"); XCTAssertEqual(try onDisk(), [copy(1), copy(2), "skipped.json"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: kept.path)[.posixPermissions] as? Int, 0o600); XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
        // Also after a restart nothing is fetched twice, the damaged one included.
        for copies in [copies, try self.copies()] { try fetch(copies); XCTAssertEqual(bucket.reads, []); XCTAssertEqual(copies.mails.map(\.subject), ["Second", "First"]) }
        // Gone at the Worker, so gone here, also from the disk.
        bucket.files[copy(1)] = nil; bucket.files[copy(3)] = nil; try fetch(copies); XCTAssertEqual(copies.mails.map(\.subject), ["Second"]); XCTAssertEqual(try onDisk(), [copy(2), "skipped.json"])
        // Gone between the list and the fetch.
        try leave(6, "Late"); bucket.gone = [copy(6)]; try fetch(copies); XCTAssertEqual(copies.mails.count, 1); bucket.gone = []; try fetch(copies); XCTAssertEqual(copies.mails.first?.subject, "Late")
        try copies.forget(); XCTAssertEqual(copies.mails, []); XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path)); XCTAssertNoThrow(try copies.forget())
    }

    func testADeviceFetchesTheNewestFirst() throws {
        let copies = try copies(); for number in 1...130 { try leave(number, "\(number)", uploaded: Double(number + 1)) }
        try fetch(copies); XCTAssertEqual(bucket.reads, (111...130).reversed().map(copy))
        for _ in 2...5 { try fetch(copies); XCTAssertEqual(bucket.reads.count, 20) }
        XCTAssertEqual(copies.mails.map(\.subject), (31...130).reversed().map(String.init))
        // Uploaded in the same second as the oldest was made, so it could still be newer. The rest can't.
        try fetch(copies); XCTAssertEqual(bucket.reads, [copy(30)]); for copies in [copies, try self.copies()] { try fetch(copies); XCTAssertEqual(bucket.reads, []); XCTAssertEqual(copies.mails.count, 100) }
        // Each new one moves the limit up, so the ones after it aren't fetched for nothing.
        for number in 131...150 { try leave(number, "\(number)", uploaded: 1000) }; try leave(40, "40", uploaded: 41); try fetch(copies); XCTAssertEqual(bucket.reads.count, 20); XCTAssertEqual(copies.mails.last?.subject, "51")
        // Room again after deleting on the Mac.
        for number in 141...150 { bucket.files[copy(number)] = nil }; try fetch(copies); XCTAssertEqual(copies.mails.map(\.subject), (41...140).reversed().map(String.init))
    }

    /// An older Worker doesn't say when a copy was uploaded.
    func testWithoutTimesADeviceFetchesAllOnce() throws {
        let copies = try copies(); for number in 1...130 { try leave(number, "\(number)") }; bucket.files[copy(500)] = Data([1])
        for round in 1...7 { try fetch(copies); XCTAssertEqual(bucket.reads.count, round < 7 ? 20 : 11) }
        XCTAssertEqual(copies.mails.map(\.subject), (31...130).reversed().map(String.init)); XCTAssertEqual(try onDisk().count, 101)
        for copies in [copies, try self.copies()] { try fetch(copies); XCTAssertEqual(bucket.reads, []); XCTAssertEqual(copies.mails.count, 100) }
        // With room again the older ones count, but never the damaged one.
        bucket.files[copy(130)] = nil; for _ in 1...2 { try fetch(copies); XCTAssertFalse(bucket.reads.contains(copy(500))) }; XCTAssertEqual(copies.mails.count, 100); XCTAssertEqual(copies.mails.last?.subject, "30")
    }

    func testADeviceRefusesABoxThatIsTooLarge() throws {
        let copies = try copies(), box = try seal("Fits", at: 1, id: id(1), for: chip.publicKey); bucket.files[copy(1)] = box + Data(count: 300_001 - box.count); bucket.files[copy(2)] = Data(count: 300_000)
        try fetch(copies); XCTAssertEqual(bucket.reads.count, 2); XCTAssertEqual(copies.mails, []); XCTAssertEqual(try onDisk(), ["skipped.json"]); try fetch(copies); XCTAssertEqual(bucket.reads, [])
        // One that is that large and opens.
        let own = P256.KeyAgreement.PrivateKey(), ours = own.publicKey.x963Representation, theirs = chip.publicKey.x963Representation
        let key = try own.sharedSecretFromKeyAgreement(with: chip.publicKey).hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("passrat-mail-v1".utf8) + ours + theirs, outputByteCount: 32)
        for (number, size) in [(3, 300_000), (4, 300_001)] {
            let start = #"{"at":1,"from":"","to":"","subject":"","links":[],"attachments":[],"text":""#, text = start + String(repeating: "a", count: size - 93 - start.utf8.count - 2) + #""}"#
            bucket.files[copy(number)] = ours + (try AES.GCM.seal(Data(text.utf8), using: key, authenticating: Data("passrat-mail-v1 \(id(number))".utf8)).combined!); XCTAssertEqual(bucket.files[copy(number)]?.count, size)
        }
        try fetch(copies); XCTAssertEqual(copies.mails.map(\.id), [id(3)])
    }

    func testStrangeFilesOnADeviceAreDeleted() throws {
        try leave(1, "First"); try leave(2, "Second"); let first = try copies(); try fetch(first)
        // From an earlier version, for another device, damaged, half written and a folder.
        for name in ["\(id(1)).bin", "mail-\(id(1))-0a1b2c3d-0000-4000-8000-000000000002.bin", copy(2), ".made-up.tmp"] { try Data([1]).write(to: folder.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(copy(3)), withIntermediateDirectories: true); try Data("{".utf8).write(to: folder.appendingPathComponent("skipped.json"))
        let copies = try copies(); XCTAssertEqual(copies.mails.map(\.subject), ["First"]); XCTAssertEqual(try onDisk(), [copy(1), "skipped.json"]); try copies.load(for: device)
        try fetch(copies); XCTAssertEqual(bucket.reads, [copy(2)], "whole at the Worker"); XCTAssertEqual(copies.mails.count, 2)
        // A key that can't be used now is not a reason to delete anything.
        XCTAssertThrowsError(try MailCopies(directory: root, key: BrokenKey()).load(for: device)); XCTAssertEqual(try onDisk().filter { $0.hasPrefix("mail-") }, [copy(1), copy(2)])
        XCTAssertNil(try Mailbox.open(Data([1]), id: id(1), with: BrokenKey()))
    }

    func testTheFirstProblemOnADeviceCounts() throws {
        let copies = try copies(); try leave(1, "First"); bucket.files[copy(2)] = Data([1]); try leave(3, "Third")
        func stop(_ name: String) throws -> Data? { if name == copy(3) { throw MemberProblem.slowDown }; return bucket.files[name] }
        // What came before it is kept.
        XCTAssertThrowsError(try fetch(copies, stop)) { XCTAssertEqual($0 as? MemberProblem, .slowDown) }; XCTAssertEqual(copies.mails.map(\.subject), ["First"]); XCTAssertEqual(try onDisk(), [copy(1), "skipped.json"])
        // The list of what is skipped can't be written, because a folder has its name.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("skipped.json")); try FileManager.default.createDirectory(at: folder.appendingPathComponent("skipped.json/made-up"), withIntermediateDirectories: true)
        bucket.files[copy(0)] = Data([1]); XCTAssertThrowsError(try fetch(copies, stop)) { XCTAssertEqual($0 as? MemberProblem, .slowDown) }
        bucket.files[copy(0)] = nil; XCTAssertThrowsError(try fetch(copies)) { XCTAssertNil($0 as? MemberProblem) }; XCTAssertEqual(copies.mails.count, 2)
    }

    /// The Worker counts requests, and some devices sync every few seconds.
    func testADeviceWaitsHalfAMinuteBetweenFetches() throws {
        let copies = try copies(); for number in 1...50 { try leave(number, "\(number)") }
        try fetch(copies); XCTAssertEqual(bucket.reads.count, 20)
        for _ in 1...3 { clock += 9; try sync(copies); XCTAssertEqual(bucket.reads, []) }
        // What is gone still goes at once.
        bucket.files[copy(1)] = nil; try sync(copies); XCTAssertEqual(copies.mails.count, 19)
        clock += 3; try sync(copies); XCTAssertEqual(bucket.reads.count, 20)
        clock -= 3600; try sync(copies); XCTAssertEqual(bucket.reads.count, 10, "the clock was set back"); XCTAssertEqual(copies.mails.count, 49)
        // Nothing was fetched, so there is nothing to wait for.
        clock += 30; try sync(copies); try leave(51, "New"); clock += 1; try sync(copies); XCTAssertEqual(bucket.reads, [copy(51)])
    }
}
