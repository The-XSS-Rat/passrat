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
        func names() throws -> [String] { if let problem { throw problem }; return Array(files.keys) }
        func read(_ name: String) throws -> Data? { reads.append(name); return gone.contains(name) ? nil : files[name] }
        func write(_ name: String, _ data: Data) throws { if let problem { throw problem }; files[name] = data; if let lost { throw lost } }
        func delete(_ name: String) throws { if let problem { throw problem }; if stuck { throw StoreProblem.unreachable }; files[name] = nil }
        func has(_ name: String) throws -> Bool { files[name] != nil }
    }
    /// Where the private key is, in place of the Keychain.
    private final class Place { var key: Data?; var stuck = false }
    private struct Example: Decodable {
        struct Content: Decodable { let at: Double; let from, to, subject, text: String; let links, attachments: [String] }
        let privateKey, box: Data; let id: String; let mail: Content
    }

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
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: example.privateKey), mail = try XCTUnwrap(Mailbox.open(example.box, id: example.id, with: key)), there = example.mail
        XCTAssertEqual(mail, Mail(id: example.id, at: Date(timeIntervalSince1970: there.at), from: there.from, to: there.to, subject: there.subject, text: there.text, links: there.links, attachments: there.attachments))
        XCTAssertFalse(mail.subject.isEmpty)
        // Anything else opens to nothing.
        for place in [0, 1, 40, 65, 77, example.box.count - 1] { var box = example.box; box[place] ^= 1; XCTAssertNil(Mailbox.open(box, id: example.id, with: key), "byte \(place)") }
        XCTAssertNil(Mailbox.open(example.box, id: id(1), with: key), "moved to another name")
        XCTAssertNil(Mailbox.open(example.box, id: example.id, with: P256.KeyAgreement.PrivateKey()), "for another Mac")
        for count in [0, 10, 65, 80, 92] { XCTAssertNil(Mailbox.open(Data(example.box.prefix(count)), id: example.id, with: key), "\(count) bytes") }
    }

    func testTurningOnGivesTheWorkerTheKey() throws {
        let mailbox = mailbox(); XCTAssertFalse(mailbox.isOn); XCTAssertTrue(try mailbox.mails(store: bucket).isEmpty)
        try mailbox.turnOn(store: bucket); XCTAssertTrue(mailbox.isOn)
        let saved = try P256.KeyAgreement.PrivateKey(rawRepresentation: XCTUnwrap(place.key)), left = try JSONDecoder().decode([String: Data].self, from: XCTUnwrap(bucket.files["mail-key.json"]))
        XCTAssertEqual(left, ["key": saved.publicKey.x963Representation]); XCTAssertEqual(left["key"]?.count, 65)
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
        let mailbox = mailbox(); try mailbox.turnOn(store: bucket); try mailbox.setProjects(["shop"]); try put(1, "First", at: 100); bucket.files["mail-damaged.bin"] = Data([1]); bucket.files["other.json"] = Data([1])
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
}
