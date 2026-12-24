import CryptoKit
import XCTest
@testable import PassRatCore

final class PhoneAnswerTests: XCTestCase {
    typealias Bucket = PhoneAlertTests.Bucket
    private struct Example: Decodable { let id, host, mailbox: String; let key, box: Data; let question: PhoneQuestion }
    private let question = PhoneQuestion(id: UUID().uuidString.lowercased(), agent: "Claude", topic: "Made up", text: "Go on?", options: ["Yes", "No"])

    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func phone(id: String = "phone", key: Data = Phones.random(32), host: String = "a.workers.dev", passkey: PhonePasskey? = nil) -> Phone {
        Phone(id: id, name: "My iPhone", added: Date(), endpoint: URL(string: "https://web.push.apple.com/x")!, host: host, publicKey: Data(), auth: Data(), key: key, passkey: passkey)
    }
    private func phones(_ all: [Phone]) throws -> Phones {
        let list = try JSONSerialization.jsonObject(with: JSONEncoder().encode(all))
        try Vault.writePrivate(JSONSerialization.data(withJSONObject: ["sender": P256.Signing.PrivateKey().rawRepresentation.base64EncodedString(), "phones": list]), to: root.appendingPathComponent("phones.json"))
        return try Phones(directory: root, line: PhoneAlertTests.Line())
    }

    /// What the page does. `testReadsThePage` checks that against the real one.
    private func reply(_ phone: Phone, _ signer: P256.Signing.PrivateKey, to asked: PhoneQuestion? = nil, option: String = "Yes", signed: String? = nil, origin: String? = nil, type: String = "webauthn.get", flags: UInt8 = 5, site: String? = nil, for file: String? = nil) throws -> Data {
        let asked = asked ?? question
        let client = try JSONSerialization.data(withJSONObject: ["type": type, "challenge": phone.challenge(asked, signed ?? option).webBase64, "origin": origin ?? "https://\(phone.host)", "crossOrigin": false])
        let data = Data(SHA256.hash(data: Data((site ?? phone.host).utf8))) + [flags, 0, 0, 0, 1]
        let signature = try signer.signature(for: data + Data(SHA256.hash(data: client))).derRepresentation
        let text = ["option": option, "credential": Data([1, 2]).base64EncodedString(), "publicKey": signer.publicKey.x963Representation.base64EncodedString(), "client": client.base64EncodedString(), "data": data.base64EncodedString(), "signature": signature.base64EncodedString()]
        return try AES.GCM.seal(try JSONEncoder().encode(text), using: phone.derive("passrat-phone-answer-v1"), authenticating: Data("passrat-phone-answer-v1 \(phone.id) \(file ?? asked.id)".utf8)).combined!
    }

    /// Made by the page itself in a browser with a made-up passkey, with ANSWER_EXAMPLE in the Worker's test.
    func testReadsThePage() throws {
        let example = try JSONDecoder().decode(Example.self, from: Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("answer-example.json")))
        let phone = phone(id: example.id, key: example.key, host: example.host)
        XCTAssertEqual(phone.mailbox, example.mailbox); XCTAssertEqual(phone.read(example.box, for: example.question)?.option, "Yes, it is")
        XCTAssertNil(self.phone(id: example.id, key: example.key, host: "b.workers.dev").read(example.box, for: example.question))
    }

    func testTakesOnlyASignedAnswerToThisQuestion() throws {
        let phone = phone(), signer = P256.Signing.PrivateKey(), other = PhoneQuestion(id: question.id, agent: "Claude", topic: "Made up", text: "Delete it all?", options: question.options)
        XCTAssertEqual(phone.read(try reply(phone, signer), for: question)?.option, "Yes")
        let bad: [(String, Data)] = [
            ("another option than the signed one", try reply(phone, signer, option: "Yes", signed: "No")), ("not an option", try reply(phone, signer, option: "Maybe")),
            ("other words with the same id", try reply(phone, signer, to: other)), ("another page", try reply(phone, signer, origin: "https://evil.example")), ("another site's key", try reply(phone, signer, site: "evil.example")),
            ("making a key", try reply(phone, signer, type: "webauthn.create")), ("no Face ID", try reply(phone, signer, flags: 1)), ("nobody there", try reply(phone, signer, flags: 4)),
            ("another question's file", try reply(phone, signer, for: "x")), ("another phone's key", try reply(self.phone(), signer)), ("noise", Data(repeating: 7, count: 300)), ("too long", Data(repeating: 7, count: 9000)), ("nothing", Data()),
        ]
        for (why, box) in bad { XCTAssertNil(phone.read(box, for: question), why) }
    }

    func testPassesQuestionsAndAnswersOn() throws {
        let one = phone(id: "one"), two = phone(id: "two"), phones = try phones([one, two]), bucket = Bucket(), signer = P256.Signing.PrivateKey()
        try phones.publish([question], store: bucket)
        XCTAssertEqual(Set(bucket.names()), [one.questionsFile, two.questionsFile])
        XCTAssertFalse(String(decoding: bucket.files[one.questionsFile]!, as: UTF8.self).contains("Go on"))
        XCTAssertNoThrow(try AES.GCM.open(AES.GCM.SealedBox(combined: bucket.files[one.questionsFile]!), using: one.derive("passrat-phone-ask-v1"), authenticating: Data("passrat-phone-ask-v1 one".utf8)))
        XCTAssertTrue(try phones.answers(to: [question], store: bucket).isEmpty)

        bucket.files[one.answerFile(question.id)] = try reply(one, signer); bucket.files[two.answerFile(question.id)] = try reply(two, P256.Signing.PrivateKey(), option: "No")
        XCTAssertEqual(try phones.answers(to: [question], store: bucket), [PhoneAnswer(question: question.id, option: "Yes", phone: "My iPhone")], "the first one counts")
        XCTAssertEqual(Set(bucket.names()), [one.questionsFile, two.questionsFile]); XCTAssertTrue(try phones.answers(to: [question], store: bucket).isEmpty)

        // The key of the first answer stays, also after a restart.
        let again = try Phones(directory: root, line: PhoneAlertTests.Line())
        XCTAssertNil(again.all.first { $0.id == "two" }?.passkey, "an answer that didn't count gives no key")
        bucket.files[one.answerFile(question.id)] = try reply(one, P256.Signing.PrivateKey()); XCTAssertTrue(try again.answers(to: [question], store: bucket).isEmpty)
        bucket.files[one.answerFile(question.id)] = try reply(one, signer, option: "No"); XCTAssertEqual(try again.answers(to: [question], store: bucket).map(\.option), ["No"])
        try again.remove(id: "one", store: bucket); XCTAssertEqual(bucket.names(), [two.questionsFile])
    }
}
