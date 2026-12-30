import CryptoKit
import XCTest
@testable import PassRatCore

final class PhoneAlertTests: XCTestCase {
    final class Bucket: SyncStore {
        var files: [String: Data] = [:]
        func names() -> [String] { Array(files.keys) }
        func read(_ name: String) -> Data? { files[name] }
        func write(_ name: String, _ data: Data) { files[name] = data }
        func delete(_ name: String) { files[name] = nil }
        func has(_ name: String) -> Bool { files[name] != nil }
    }
    final class Line: PushLine {
        var status: Int? = 201, sent: [URLRequest] = []
        func send(_ request: URLRequest) -> Int? { sent.append(request); return status }
    }
    private struct Example: Decodable { let secret, sender, box: Data; let id, number, code: String }

    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func raw(_ text: String) -> Data {
        var text = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        return Data(base64Encoded: text)!
    }

    /// What the page does. `testReadsThePage` checks that against the real one.
    private func answer(_ invite: PhoneInvite, endpoint: String = "https://web.push.apple.com/abc", phone: P256.KeyAgreement.PrivateKey, auth: Data) throws -> Data {
        let text = ["endpoint": endpoint, "publicKey": phone.publicKey.x963Representation.base64EncodedString(), "auth": auth.base64EncodedString(), "key": Phones.random(32).base64EncodedString()]
        return try AES.GCM.seal(try JSONEncoder().encode(text), using: invite.derive("passrat-phone-pair-v1"), authenticating: Data("passrat-phone-v1 \(invite.id)".utf8)).combined!
    }

    private func open(_ body: Data, _ phone: P256.KeyAgreement.PrivateKey, _ auth: Data) throws -> Data {
        let salt = body.prefix(16), theirs = body.dropFirst(21).prefix(65), box = Data(body.dropFirst(86))
        let shared = try phone.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: theirs))
        let input = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: auth, sharedInfo: Data("WebPush: info\0".utf8) + phone.publicKey.x963Representation + theirs, outputByteCount: 32)
        func derive(_ info: String, _ count: Int) -> SymmetricKey { HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: salt, info: Data("Content-Encoding: \(info)\0".utf8), outputByteCount: count) }
        let nonce = try AES.GCM.Nonce(data: derive("nonce", 12).withUnsafeBytes { Data($0) })
        return try AES.GCM.open(AES.GCM.SealedBox(nonce: nonce, ciphertext: box.dropLast(16), tag: box.suffix(16)), using: derive("aes128gcm", 16))
    }

    /// The example in RFC 8291, section 5.
    func testEncryptsLikeTheStandard() throws {
        let body = try WebPush.seal(Data("When I grow up, I want to be a watermelon".utf8),
            publicKey: raw("BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"), auth: raw("BTBZMqHH6r4Tts7J_aSIgg"), salt: raw("DGv6ra1nlYgDCS1FRnbzlw"),
            with: P256.KeyAgreement.PrivateKey(rawRepresentation: raw("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw")))
        XCTAssertEqual(body, raw("DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN"))
    }

    /// Made by the page itself in a browser, with PHONE_EXAMPLE in the Worker's test.
    func testReadsThePage() throws {
        let example = try JSONDecoder().decode(Example.self, from: Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("phone-example.json")))
        let invite = PhoneInvite(secret: example.secret, expires: Date().addingTimeInterval(600), name: "Phone", host: "passrat.example.workers.dev", sender: example.sender)
        XCTAssertEqual(invite.id, example.id); XCTAssertEqual(invite.address, "https://passrat.example.workers.dev/phone#\(example.code)")
        try Vault.writePrivate(JSONSerialization.data(withJSONObject: ["sender": P256.Signing.PrivateKey().rawRepresentation.base64EncodedString(), "phones": [Any](), "invite": JSONSerialization.jsonObject(with: JSONEncoder().encode(invite))]), to: root.appendingPathComponent("phones.json"))
        let bucket = Bucket(); bucket.files["phone-\(invite.id).bin"] = example.box
        let match = try XCTUnwrap(try Phones(directory: root, line: Line()).look(store: bucket))
        XCTAssertEqual(match.number, example.number); XCTAssertEqual(match.phone.endpoint.absoluteString, "https://web.push.apple.com/made-up")
    }

    func testAddsAPhoneAndSendsAlerts() throws {
        let line = Line(), bucket = Bucket(), phones = try Phones(directory: root, line: line), key = P256.KeyAgreement.PrivateKey(), auth = Phones.random(16)
        XCTAssertThrowsError(try phones.invite(name: " ", host: "a.workers.dev", store: bucket))
        let first = try phones.invite(name: "Old", host: "a.workers.dev", store: bucket), invite = try phones.invite(name: "My iPhone", host: "a.workers.dev", store: bucket)
        XCTAssertEqual(bucket.names(), ["phone-\(invite.id).json"], "a new code ends the one before"); XCTAssertNotEqual(first.id, invite.id)
        XCTAssertFalse(String(decoding: bucket.files["phone-\(invite.id).json"]!, as: UTF8.self).contains(invite.secret.base64EncodedString()))
        XCTAssertNil(try phones.look(store: bucket))

        bucket.files["phone-\(invite.id).bin"] = Data(repeating: 1, count: 300)
        XCTAssertThrowsError(try phones.look(store: bucket)) { XCTAssertEqual($0 as? PhoneProblem, .badAnswer) }
        for bad in ["https://example.com/x", "http://web.push.apple.com/x", "https://evilpush.apple.com/x", "https://web.push.apple.com:8443/x", "https://a@web.push.apple.com/x"] {
            bucket.files["phone-\(invite.id).bin"] = try answer(invite, endpoint: bad, phone: key, auth: auth)
            XCTAssertThrowsError(try phones.look(store: bucket), bad)
        }

        bucket.files["phone-\(invite.id).bin"] = try answer(invite, phone: key, auth: auth)
        let match = try XCTUnwrap(try phones.look(store: bucket))
        XCTAssertThrowsError(try phones.approve(number: "000 00", store: bucket)); XCTAssertTrue(phones.all.isEmpty)
        try phones.approve(number: match.number, store: bucket)
        XCTAssertEqual(phones.all.map(\.name), ["My iPhone"]); XCTAssertEqual(bucket.names(), [phones.all[0].questionsFile], "an empty list tells the page it was allowed"); XCTAssertNil(phones.waiting)

        XCTAssertTrue(phones.alert(.question).isEmpty)
        XCTAssertEqual(try line.sent.map { String(decoding: try open($0.httpBody!, key, auth), as: UTF8.self) }, ["{\"kind\":\"hello\"}\u{2}", "{\"kind\":\"question\"}\u{2}"])
        let parts = line.sent[1].value(forHTTPHeaderField: "Authorization")!.dropFirst(8).components(separatedBy: ", k="), token = parts[0].components(separatedBy: ".")
        let sender = try P256.Signing.PublicKey(x963Representation: raw(parts[1]))
        XCTAssertEqual(sender.x963Representation, invite.sender)
        XCTAssertTrue(sender.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: raw(token[2])), for: Data("\(token[0]).\(token[1])".utf8)))
        let claims = try XCTUnwrap(JSONSerialization.jsonObject(with: raw(token[1])) as? [String: Any])
        XCTAssertEqual(claims["aud"] as? String, "https://web.push.apple.com"); XCTAssertEqual(claims["sub"] as? String, "https://a.workers.dev")

        for (status, problem) in [(410, PhoneProblem.gone), (403, .refused(403)), (nil, .unreachable)] as [(Int?, PhoneProblem)] { line.status = status; XCTAssertEqual(phones.alert(.access).first?.problem as? PhoneProblem, problem) }
        // Still there after a restart, in a file only this person can read.
        let again = try Phones(directory: root, line: line)
        XCTAssertEqual(again.all, phones.all)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("phones.json").path)[.posixPermissions] as? Int, 0o600)
        try again.remove(id: match.phone.id); XCTAssertTrue(again.all.isEmpty)
    }

    func testTheSamePhoneAgainAndAnOldCode() throws {
        let bucket = Bucket(), phones = try Phones(directory: root, line: Line()), key = P256.KeyAgreement.PrivateKey(), auth = Phones.random(16)
        XCTAssertThrowsError(try phones.approve(number: "000 000", store: bucket)) { XCTAssertEqual($0 as? PhoneProblem, .tooOld) }
        for name in ["First", "Second"] {
            let invite = try phones.invite(name: name, host: "a.workers.dev", store: bucket)
            bucket.files["phone-\(invite.id).bin"] = try answer(invite, phone: key, auth: auth)
            try phones.approve(number: XCTUnwrap(phones.look(store: bucket)).number, store: bucket)
        }
        XCTAssertEqual(phones.all.map(\.name), ["Second"], "it is one phone, so it gets one alert")
    }

    /// By hand, with `Tests/phone/alerts.mjs`: a real browser, a real push service and made-up data.
    func testRealPush() throws {
        guard let folder = ProcessInfo.processInfo.environment["PHONE_ALERTS"] else { throw XCTSkip("only by hand") }
        let store = FolderStore(folder: URL(fileURLWithPath: folder)), phones = try Phones(directory: root)
        store.writeText("address", try phones.invite(name: "Test", host: "passrat.example.workers.dev", store: store).address)
        var match: PhoneMatch?
        for _ in 0..<120 where match == nil { match = try phones.look(store: store); Thread.sleep(forTimeInterval: 0.5) }
        try phones.approve(number: try XCTUnwrap(match).number, store: store)
        XCTAssertTrue(phones.alert(.question).isEmpty)
        store.writeText("sent", match!.number)
    }
}

private extension FolderStore { func writeText(_ name: String, _ text: String) { try? write(name, Data(text.utf8)) } }
