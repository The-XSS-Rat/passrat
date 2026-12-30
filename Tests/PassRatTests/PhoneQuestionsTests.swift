import CryptoKit
import XCTest
@testable import PassRat
@testable import PassRatCore

/// The open questions on the phones: shown there, and a signed answer taken once.
final class PhoneQuestionsTests: AppCase {
    private var line: StubLine!

    override func setUpWithError() throws {
        try super.setUpWithError()
        line = StubLine()
    }

    /// What the page sends back for a question: the option, signed by the phone's passkey, sealed with the phone's key.
    private func reply(_ phone: Phone, _ asked: PhoneQuestion, option: String, signer: P256.Signing.PrivateKey) throws -> Data {
        let client = try JSONSerialization.data(withJSONObject: ["type": "webauthn.get", "challenge": phone.challenge(asked, option).webBase64, "origin": "https://\(phone.host)", "crossOrigin": false])
        let data = Data(SHA256.hash(data: Data(phone.host.utf8))) + [5, 0, 0, 0, 1]
        let signature = try signer.signature(for: data + Data(SHA256.hash(data: client))).derRepresentation
        let text = ["option": option, "client": client.base64EncodedString(), "data": data.base64EncodedString(), "signature": signature.base64EncodedString()]
        return try AES.GCM.seal(try JSONEncoder().encode(text), using: phone.derive("passrat-phone-answer-v1"), authenticating: Data("passrat-phone-answer-v1 \(phone.id) \(asked.id)".utf8)).combined!
    }

    func testTheOpenQuestionGoesToThePhoneAndTheSignedAnswerIsTakenOnce() throws {
        let (phone, signer) = madePhone()
        let phones = try keepPhones([phone], in: dir, line: line)
        let store = bucket! as SyncStore
        let shown = PhoneQuestions(phones, service.questions, service.log) { store }

        _ = service.handle(Request(action: "ask", name: "Which?", names: ["Yes", "No"], reason: "Release"))
        shown.changed()
        XCTAssertTrue(wait { self.bucket.files[phone.questionsFile] != nil })
        XCTAssertFalse(String(decoding: bucket.files[phone.questionsFile]!, as: UTF8.self).contains("Which?"), "the question is sealed")

        // The phone answers with its passkey: the question closes and the Mac logs it.
        let open = try XCTUnwrap(service.questions.all.first)
        let asked = PhoneQuestion(id: open.id, agent: open.agent, topic: open.topic, text: open.text, options: open.options)
        bucket.files[phone.answerFile(asked.id)] = try reply(phone, asked, option: "No", signer: signer)
        XCTAssertTrue(shown.look() == false, "nothing is open any more")
        XCTAssertFalse(service.questions.isOpen(open.id))
        XCTAssertTrue(service.log.all.contains { $0.what == "Question answered on My iPhone" })
        XCTAssertNil(bucket.files[phone.questionsFile], "the phone gets no more questions")
    }

    func testAnAnswerWithoutThePasskeyIsIgnored() throws {
        let (phone, _) = madePhone()
        let phones = try keepPhones([phone], in: dir, line: line)
        let store = bucket! as SyncStore
        let shown = PhoneQuestions(phones, service.questions, service.log) { store }
        _ = service.handle(Request(action: "ask", name: "Which?", names: ["Yes", "No"], reason: "Release"))
        let open = try XCTUnwrap(service.questions.all.first)
        let asked = PhoneQuestion(id: open.id, agent: open.agent, topic: open.topic, text: open.text, options: open.options)
        // Signed by someone else's key.
        bucket.files[phone.answerFile(asked.id)] = try reply(phone, asked, option: "Yes", signer: P256.Signing.PrivateKey())
        XCTAssertTrue(shown.look())
        XCTAssertTrue(service.questions.isOpen(open.id), "a wrong signature doesn't close it")
        XCTAssertNil(bucket.files[phone.answerFile(asked.id)], "the bad answer is taken away")
    }

    func testNoPhoneMeansNothingIsShown() throws {
        let phones = try keepPhones([], in: dir, line: line)
        let store = bucket! as SyncStore
        let shown = PhoneQuestions(phones, service.questions, service.log) { store }
        _ = service.handle(Request(action: "ask", name: "Which?", names: ["Yes", "No"], reason: "Release"))
        XCTAssertFalse(shown.look())
        XCTAssertTrue(bucket.files.isEmpty, "nothing leaves the Mac without a phone")
    }

    func testNoConnectionKeepsTryingLater() throws {
        let (phone, _) = madePhone()
        let phones = try keepPhones([phone], in: dir, line: line)
        let shown = PhoneQuestions(phones, service.questions, service.log) { throw PhoneProblem.unreachable }
        _ = service.handle(Request(action: "ask", name: "Which?", names: ["Yes", "No"], reason: "Release"))
        XCTAssertTrue(shown.look(), "it looks again when the connection is back")
    }
}
