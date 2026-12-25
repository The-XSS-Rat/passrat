import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// A device that joins with a serial key, against the code of the Mac app and a small copy of the Worker's rules.
class MemberCase: XCTestCase {
    final class Line: MemberLine {
        let bucket: MemoryStore
        var token: (text: String, serial: String, device: String)?, reads = 0, liar = false
        init(_ bucket: MemoryStore) { self.bucket = bucket }

        private struct Serial: Decodable { let owner: String; let proof: Data }
        func redeem(access: Data, device: String) throws -> (token: String, owner: String, proof: Data) {
            let id = SHA256.hash(data: access).map { String(format: "%02x", $0) }.joined()
            guard let data = bucket.files["serial-\(id).json"], token == nil || token!.device == device else { throw MemberProblem.refused }
            let serial = try JSONDecoder().decode(Serial.self, from: data)
            bucket.files["used-\(id).json"] = Data("{\"device\":\"\(device)\"}".utf8)
            token = (UUID().uuidString, id, device)
            return (token!.text, serial.owner, liar ? Data(serial.proof.reversed()) : serial.proof)
        }
        private func check(_ text: String) throws -> String {
            guard let token, token.text == text, bucket.files["serial-\(token.serial).json"] != nil else { throw MemberProblem.cutOff }
            return token.device
        }
        func files(token: String) throws -> [(name: String, tag: String)] {
            let device = try check(token)
            return bucket.files.filter { $0.key.hasSuffix("_\(device).passrat-sync") }.map { ($0.key, SHA256.hash(data: $0.value).description) }
        }
        func file(_ name: String, token: String) throws -> Data? { _ = try check(token); reads += 1; return bucket.files[name] }
        func put(card: Data, token: String) throws { bucket.files["\(try check(token)).passrat-pc"] = card }
        func put(changes: Data, token: String) throws { bucket.files["\(try check(token)).passrat-changes"] = changes }
    }
    final class Tokens: TokenPlace {
        var token: String?
        func load() -> String? { token }
        func save(_ token: String) { self.token = token }
        func delete() { token = nil }
    }

    var root: URL!
    let bucket = MemoryStore(), ok = LAContext(), tokens = Tokens(), key = SoftKey(), syncKey = P256.KeyAgreement.PrivateKey()
    lazy var line = Line(bucket)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("phone"), withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    struct Phone {
        let vault: Vault, member: Member
        var logins: [Login] { vault.list() }
        var projects: [Project] { vault.projects }
        var state: Member.State { member.state }
        func sync() throws { try member.sync() }
        func join(_ serial: String) throws { try member.join(serial) }
    }
    /// Also stands for opening the app again.
    func phone() throws -> Phone {
        let directory = root.appendingPathComponent("phone"), vault = try Vault(directory: directory, key: key, name: "iPhone")
        return Phone(vault: vault, member: Member(directory: directory, vault: vault, syncKey: syncKey, tokens: tokens, files: true) { _ in self.line })
    }
    func mac(_ name: String = "Pro") throws -> (vault: Vault, sharing: Sharing) {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vault = try Vault(directory: dir, key: SoftKey(), name: name), sharing = Sharing(vault: vault, directory: dir, syncKey: P256.KeyAgreement.PrivateKey()) { _ in self.bucket }
        _ = try sharing.moveToCloud(R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!, store: bucket, leaveOut: [], tidy: false)
        try sharing.setWorker("worker.example")
        return (vault, sharing)
    }
    func passwords(_ phone: Phone) throws -> [String] { try phone.logins.map { "\($0.title) \(try phone.vault.openPassword(id: $0.id, context: ok).password)" } }

    func join(_ phone: Phone, _ sharing: Sharing, _ shared: Set<String>) throws {
        try phone.join(try sharing.makeSerial(name: "My iPhone", shared: shared, edits: false))
        for _ in 0..<6 { sharing.sync(); try phone.sync() }
        let waiting = try XCTUnwrap(sharing.state.serials.first { $0.number != nil })
        XCTAssertEqual(phone.state, .joining(number: waiting.number))
        try sharing.approve(serial: waiting.id, number: waiting.number!, context: ok)
        try phone.sync()
    }
}

final class MemberTests: MemberCase {
    func testJoinShareEditAndRemove() throws {
        let (vault, sharing) = try mac()
        try vault.save([.init(site: "one.example", username: "rat", password: "1"), .init(site: "never.example", username: "rat", password: "never")])
        let work = try vault.addProject(name: "work")
        try vault.saveSecrets([.init(name: "KEY", value: "k")], project: work.id, environment: "dev")
        let login = "login/https://one.example/rat"
        let serial = try sharing.makeSerial(name: "My iPhone", shared: [login, work.id], edits: false)
        var phone = try phone()
        XCTAssertThrowsError(try phone.join("PR1-nonsense")) { XCTAssertEqual($0 as? MemberProblem, .badSerial) }
        try phone.join(serial.lowercased())
        for round in 0..<8 {
            sharing.sync(); try phone.sync()
            // The app may be closed halfway. The number changes then, on both.
            if round == 2 { phone = try self.phone() }
        }
        let waiting = try XCTUnwrap(sharing.state.serials.first), number = try XCTUnwrap(waiting.number)
        XCTAssertEqual(phone.state, .joining(number: number))
        XCTAssertEqual(phone.logins, [], "nothing before approval")
        try sharing.approve(serial: waiting.id, number: number, context: ok)
        try phone.sync()
        XCTAssertEqual(phone.state, .joined)
        XCTAssertEqual(try passwords(phone), ["https://one.example 1"])
        XCTAssertEqual(try phone.vault.openSecrets(ids: [phone.vault.secrets(project: work.id)[0].id], context: ok), ["KEY": "k"])
        let saved = String(decoding: try Data(contentsOf: root.appendingPathComponent("phone/member.json")), as: UTF8.self)
        XCTAssertFalse(String(decoding: try Data(contentsOf: root.appendingPathComponent("phone/vault.json")), as: UTF8.self).contains("never.example"))
        XCTAssertFalse(saved.contains("\"pair\""), "nothing of the serial key stays")

        // A new password for the same login arrives by itself. Unchanged files aren't fetched again.
        try vault.save(site: "one.example", username: "rat", password: "2")
        sharing.sync(); try phone.sync()
        XCTAssertEqual(try passwords(phone), ["https://one.example 2"])
        let reads = line.reads
        try phone.sync()
        XCTAssertEqual(line.reads, reads)

        // An old file put back is refused.
        let name = try XCTUnwrap(bucket.files.keys.first { $0.hasSuffix("_\(line.token!.device).passrat-sync") }), old = bucket.files[name]
        try sharing.edit(person: line.token!.device, name: "My iPhone", shared: [login], edits: false, context: ok)
        try phone.sync()
        XCTAssertEqual(phone.projects, [])
        bucket.files[name] = old
        try phone.sync()
        XCTAssertEqual(phone.projects, [])

        // Offline keeps everything, removing on the Mac deletes everything.
        phone = try self.phone()
        XCTAssertEqual(try passwords(phone), ["https://one.example 2"])
        try sharing.remove(person: line.token!.device)
        XCTAssertThrowsError(try phone.sync()) { XCTAssertEqual($0 as? MemberProblem, .cutOff) }
        XCTAssertEqual(phone.state, .cutOff); XCTAssertEqual(phone.logins, []); XCTAssertEqual(phone.projects, []); XCTAssertNil(tokens.token)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("phone/member.json").path))
        XCTAssertFalse(String(decoding: try Data(contentsOf: root.appendingPathComponent("phone/vault.json")), as: UTF8.self).contains("one.example"))
        XCTAssertThrowsError(try phone.join(serial)) { XCTAssertEqual($0 as? MemberProblem, .refused) }

        // A removed device can come back with a new serial key, as a new device.
        line.token = nil
        try join(phone, sharing, [login])
        XCTAssertEqual(try passwords(phone), ["https://one.example 2"])
        try phone.member.leave()
        XCTAssertEqual(phone.state, .none); XCTAssertEqual(phone.logins, [])
    }

    func testFilesArriveWithTheirContent() throws {
        let (vault, sharing) = try mac(), phone = try phone()
        let work = try vault.addProject(name: "work")
        let id = try vault.addFile(Data("made-up".utf8), name: "made-up.txt", project: work.id)
        try join(phone, sharing, [work.id])
        XCTAssertEqual(phone.vault.files(project: work.id).map(\.here), [true])
        XCTAssertEqual(try phone.vault.openFile(id: id, context: ok).data, Data("made-up".utf8))
    }

    func testApprovedBeforeThisDeviceShowsTheNumber() throws {
        // Which side has the number first depends on the ids, so both are new each time.
        for i in 0..<40 {
            bucket.files.removeAll()
            let (_, sharing) = try mac("Pro \(i)"), phone = try phone()
            try phone.join(try sharing.makeSerial(name: "My iPhone", shared: ["login/https://one.example/rat"], edits: false))
            while phone.state == .joining(number: nil) {
                sharing.sync()
                if let waiting = sharing.state.serials.first(where: { $0.number != nil }) {
                    try sharing.approve(serial: waiting.id, number: waiting.number!, context: ok)
                    XCTAssertThrowsError(try phone.sync()) { XCTAssertEqual($0 as? MemberProblem, .tooEarly) }
                    XCTAssertEqual(phone.state, .none)
                    return
                }
                try phone.sync()
            }
            try phone.member.leave()
            line.token = nil
            for serial in sharing.state.serials { try sharing.cancelSerial(id: serial.id) }
        }
        XCTFail("the Mac never had the number first")
    }

    func testAnotherMacThanTheSerialKeySaysIsRefused() throws {
        let (_, sharing) = try mac(), phone = try phone()
        line.liar = true
        try phone.join(try sharing.makeSerial(name: "My iPhone", shared: ["login/https://one.example/rat"], edits: false))
        XCTAssertThrowsError(try { for _ in 0..<8 { sharing.sync(); try phone.sync() } }()) { XCTAssertEqual($0 as? MemberProblem, .wrongOwner) }
        XCTAssertEqual(phone.state, .none)
    }
}
