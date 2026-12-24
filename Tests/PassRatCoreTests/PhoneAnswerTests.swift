import CryptoKit
import XCTest
@testable import PassRatCore

final class PhoneAnswerTests: XCTestCase {
    typealias Bucket = PhoneAlertTests.Bucket
    private struct Example: Decodable { let host, number, mailbox: String; let secret, sender, pair, box: Data; let question: PhoneQuestion }
    private let question = PhoneQuestion(id: UUID().uuidString.lowercased(), agent: "Claude", topic: "Made up", text: "Go on?", options: ["Yes", "No"])

    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private let signer = P256.Signing.PrivateKey()
    private func phone(id: String = "phone", signer: P256.Signing.PrivateKey? = nil) -> Phone {
        Phone(id: id, name: "My iPhone", added: Date(), endpoint: URL(string: "https://web.push.apple.com/x")!, host: "a.workers.dev", publicKey: Data(), auth: Data(), key: Phones.random(32),
              passkey: PhonePasskey(credential: Data([1, 2]), publicKey: (signer ?? self.signer).publicKey.x963Representation))
    }
    private func phones(_ all: [Phone]) throws -> Phones {
        let list = try JSONSerialization.jsonObject(with: JSONEncoder().encode(all))
        try Vault.writePrivate(JSONSerialization.data(withJSONObject: ["sender": P256.Signing.PrivateKey().rawRepresentation.base64EncodedString(), "phones": list]), to: root.appendingPathComponent("phones.json"))
        return try Phones(directory: root, line: PhoneAlertTests.Line())
    }

    /// What the page does. `testReadsThePage` checks that against the real one.
    private func reply(_ phone: Phone, to asked: PhoneQuestion? = nil, option: String = "Yes", by other: P256.Signing.PrivateKey? = nil, signed: String? = nil, origin: String? = nil, type: String = "webauthn.get", flags: UInt8 = 5, site: String? = nil, for file: String? = nil) throws -> Data {
        let asked = asked ?? question
        let client = try JSONSerialization.data(withJSONObject: ["type": type, "challenge": phone.challenge(asked, signed ?? option).webBase64, "origin": origin ?? "https://\(phone.host)", "crossOrigin": false])
        let data = Data(SHA256.hash(data: Data((site ?? phone.host).utf8))) + [flags, 0, 0, 0, 1]
        let signature = try (other ?? signer).signature(for: data + Data(SHA256.hash(data: client))).derRepresentation
        let text = ["option": option, "client": client.base64EncodedString(), "data": data.base64EncodedString(), "signature": signature.base64EncodedString()]
        return try AES.GCM.seal(try JSONEncoder().encode(text), using: phone.derive("passrat-phone-answer-v1"), authenticating: Data("passrat-phone-answer-v1 \(phone.id) \(file ?? asked.id)".utf8)).combined!
    }

    /// Added and answered by the page itself, in a browser with a made-up passkey. ANSWER_EXAMPLE in the Worker's test makes it.
    func testReadsThePage() throws {
        let example = try JSONDecoder().decode(Example.self, from: Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("answer-example.json")))
        let invite = PhoneInvite(secret: example.secret, expires: Date().addingTimeInterval(600), name: "Phone", host: example.host, sender: example.sender), bucket = Bucket()
        try Vault.writePrivate(JSONSerialization.data(withJSONObject: ["sender": P256.Signing.PrivateKey().rawRepresentation.base64EncodedString(), "phones": [Any](), "invite": JSONSerialization.jsonObject(with: JSONEncoder().encode(invite))]), to: root.appendingPathComponent("phones.json"))
        let phones = try Phones(directory: root, line: PhoneAlertTests.Line())
        bucket.files["phone-\(invite.id).bin"] = example.pair
        XCTAssertEqual(try phones.look(store: bucket)?.number, example.number); try phones.approve(number: example.number, store: bucket)
        let phone = try XCTUnwrap(phones.all.first); XCTAssertTrue(phone.canAnswer); XCTAssertEqual(phone.mailbox, example.mailbox)
        bucket.files[phone.answerFile(example.question.id)] = example.box
        XCTAssertEqual(try phones.answers(to: [example.question], store: bucket), [PhoneAnswer(question: example.question.id, option: "Yes, it is", phone: "Phone")])
        XCTAssertTrue(try phones.answers(to: [example.question], store: bucket).isEmpty, "it counts once")
    }

    func testTakesOnlyASignedAnswerToThisQuestion() throws {
        func changed(agent: String = "Claude", topic: String = "Made up", text: String = "Go on?", options: [String] = ["Yes", "No"]) -> PhoneQuestion { PhoneQuestion(id: question.id, agent: agent, topic: topic, text: text, options: options) }
        let phone = phone()
        XCTAssertEqual(phone.read(try reply(phone), for: question), "Yes")
        let bad: [(String, Data)] = [
            ("wrong signature", try reply(phone, by: P256.Signing.PrivateKey())), ("another option than the signed one", try reply(phone, option: "Yes", signed: "No")), ("not an option", try reply(phone, option: "Maybe")),
            ("another agent", try reply(phone, to: changed(agent: "Other"))), ("another thread", try reply(phone, to: changed(topic: "Other"))), ("other words", try reply(phone, to: changed(text: "Delete it all?"))), ("other options", try reply(phone, to: changed(options: ["Yes", "Never"]))),
            ("another page", try reply(phone, origin: "https://evil.example")), ("another site's key", try reply(phone, site: "evil.example")), ("making a key", try reply(phone, type: "webauthn.create")),
            ("no Face ID", try reply(phone, flags: 1)), ("nobody there", try reply(phone, flags: 4)), ("another question's file", try reply(phone, for: "x")), ("wrong phone", try reply(self.phone())),
            ("noise", Data(repeating: 7, count: 300)), ("too long", Data(repeating: 7, count: 9000)), ("nothing", Data()),
        ]
        for (why, box) in bad { XCTAssertNil(phone.read(box, for: question), why) }
        var without = phone; without.passkey = nil
        XCTAssertFalse(without.canAnswer); XCTAssertNil(without.read(try reply(phone), for: question), "added without a passkey")
        XCTAssertFalse(PhonePasskey(credential: Data([1]), publicKey: Data(count: 65)).isSound); XCTAssertFalse(PhonePasskey(credential: Data(), publicKey: signer.publicKey.x963Representation).isSound)
    }

    func testPassesQuestionsAndAnswersOn() throws {
        let one = phone(id: "one"), two = phone(id: "two"), phones = try phones([one, two]), bucket = Bucket(), other = PhoneQuestion(id: "other", agent: "Claude", topic: "Made up", text: "And this?", options: ["Yes", "No"])
        try phones.publish([question], store: bucket)
        XCTAssertEqual(Set(bucket.names()), [one.questionsFile, two.questionsFile])
        XCTAssertFalse(String(decoding: bucket.files[one.questionsFile]!, as: UTF8.self).contains("Go on"))
        XCTAssertThrowsError(try AES.GCM.open(AES.GCM.SealedBox(combined: bucket.files[one.questionsFile]!), using: two.derive("passrat-phone-ask-v1"), authenticating: Data("passrat-phone-ask-v1 one".utf8)))
        XCTAssertTrue(try phones.answers(to: [question], store: bucket).isEmpty)

        bucket.files[one.answerFile(question.id)] = try reply(one); bucket.files[two.answerFile(question.id)] = try reply(two, option: "No"); bucket.files[one.answerFile("other")] = try reply(one, to: other)
        XCTAssertEqual(try phones.answers(to: [question], store: bucket), [PhoneAnswer(question: question.id, option: "Yes", phone: "My iPhone")], "the first one counts, and only for a question that was given")
        XCTAssertEqual(Set(bucket.names()), [one.questionsFile, two.questionsFile, one.answerFile("other")]); XCTAssertTrue(try phones.answers(to: [question], store: bucket).isEmpty)

        // Someone with the shared key, but not the passkey, can encrypt an answer. It never counts, also not as the first one, and leaves no key.
        for passkey in [two.passkey, nil] {
            var phone = two; phone.passkey = passkey
            let fresh = try self.phones([phone]); bucket.files[phone.answerFile(question.id)] = try reply(phone, by: P256.Signing.PrivateKey())
            XCTAssertTrue(try fresh.answers(to: [question], store: bucket).isEmpty); XCTAssertEqual(fresh.all, [phone]); XCTAssertNil(bucket.files[phone.answerFile(question.id)])
        }

        // A removed phone can't answer any more, with or without the bucket.
        try phones.remove(id: "one"); XCTAssertTrue(try phones.answers(to: [other], store: bucket).isEmpty)
        try phones.publish([], store: bucket); XCTAssertNil(bucket.files[two.questionsFile])
        try phones.publish([question], store: bucket); try phones.remove(id: "two", store: bucket); XCTAssertNil(bucket.files[two.questionsFile])
    }
}
