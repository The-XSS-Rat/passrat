import CryptoKit
import XCTest
@testable import PassRat
@testable import PassRatCore

/// Stands for the push services. It takes the alert with `status`, or reports that nothing was reached when it is nil.
final class StubLine: PushLine {
    private let lock = NSLock()
    private var held: [URLRequest] = [], answered: Int? = 201
    var status: Int? { get { lock.withLock { answered } } set { lock.withLock { answered = newValue } } }
    var sent: [URLRequest] { lock.withLock { held } }
    func send(_ request: URLRequest) -> Int? { lock.withLock { held.append(request); return answered } }
}

/// A phone that uses real keys, so alerts can be sealed for it. Its answers are signed with the returned key.
func madePhone(_ name: String = "My iPhone") -> (phone: Phone, signer: P256.Signing.PrivateKey) {
    let signer = P256.Signing.PrivateKey()
    let phone = Phone(id: UUID().uuidString.lowercased(), name: name, added: Date(), endpoint: URL(string: "https://web.push.apple.com/x")!, host: "a.workers.dev",
                      publicKey: P256.KeyAgreement.PrivateKey().publicKey.x963Representation, auth: Data(count: 16), key: Phones.random(32),
                      passkey: PhonePasskey(credential: Data([1, 2]), publicKey: signer.publicKey.x963Representation))
    return (phone, signer)
}

/// The phones of a Mac, kept in `directory` the way PassRat keeps them, and read back by `Phones`.
func keepPhones(_ all: [Phone], in directory: URL, line: PushLine) throws -> Phones {
    let list = try JSONSerialization.jsonObject(with: JSONEncoder().encode(all))
    try Vault.writePrivate(JSONSerialization.data(withJSONObject: ["sender": P256.Signing.PrivateKey().rawRepresentation.base64EncodedString(), "phones": list]), to: directory.appendingPathComponent("phones.json"))
    return try Phones(directory: directory, line: line)
}

final class PhoneViewsTests: AppCase {
    private var line: StubLine!

    override func setUpWithError() throws {
        try super.setUpWithError()
        line = StubLine()
    }

    /// The answer a phone gives to a code, as the page makes it: sealed with the key of the code.
    private func answerToCode(_ invite: PhoneInvite) throws -> Data {
        let text = ["endpoint": "https://web.push.apple.com/abc", "publicKey": P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString(),
                    "auth": Data(count: 16).base64EncodedString(), "key": Phones.random(32).base64EncodedString()]
        return try AES.GCM.seal(try JSONEncoder().encode(text), using: invite.derive("passrat-phone-pair-v1"), authenticating: Data("passrat-phone-v1 \(invite.id)".utf8)).combined!
    }

    func testTheBellRingsWhenNobodyIsAtTheMacAndNotTwiceInAMinute() {
        var clock = Date(), rung: [PhoneAlert] = []
        let bell = PhoneBell(hasPhones: { true }) { rung.append($0); return nil }
        bell.now = { clock }; bell.pause = { clock.addTimeInterval(10) }
        // Someone is at the Mac, so nothing rings however long it waits.
        bell.idle = { 0 }
        XCTAssertEqual(bell.wait(.question, atMost: 60) { true }, .later)
        XCTAssertTrue(rung.isEmpty)
        // Quiet for a while: it rings once and says so.
        bell.idle = { 100 }
        XCTAssertEqual(bell.wait(.question) { true }, .reached)
        XCTAssertEqual(rung, [.question])
        // The same alert again within a minute is held back.
        XCTAssertEqual(bell.wait(.question, atMost: 35) { true }, .later)
        XCTAssertEqual(rung, [.question], "an agent that keeps asking can't keep the phone ringing")
        // Another kind of alert is not held back.
        XCTAssertEqual(bell.wait(.access) { false }, .seen, "nothing waits any more")
        XCTAssertEqual(bell.wait(.device) { true }, .reached)
        XCTAssertEqual(rung, [.question, .device])
    }

    func testTheBellSaysWhatWentWrongAndNothingWithoutPhones() {
        var clock = Date()
        let failing = PhoneBell(hasPhones: { true }) { _ in "No phone gets alerts." }
        failing.now = { clock }; failing.pause = { clock.addTimeInterval(10) }; failing.idle = { 100 }
        XCTAssertEqual(failing.wait(.attention) { true }, .failed("No phone gets alerts."))

        let none = PhoneBell(hasPhones: { false }) { _ in nil }
        XCTAssertFalse(none.isOn)
        XCTAssertEqual(none.wait(.hello) { true }, .off)
        none.watch(.hello) { XCTFail("nothing to watch without a phone"); return false }

        // Watching runs the same wait in the background.
        let watching = PhoneBell(hasPhones: { true }) { _ in nil }
        var checked = false
        watching.watch(.device) { checked = true; return false }
        XCTAssertTrue(wait { checked })
    }

    func testABellMadeFromThePhonesRingsThemAllAndNamesTheProblem() throws {
        let (phone, _) = madePhone()
        let phones = try keepPhones([phone], in: dir, line: line)
        var clock = Date()
        let bell = PhoneBell(phones)
        bell.now = { clock }; bell.pause = { clock.addTimeInterval(10) }; bell.idle = { 100 }
        XCTAssertTrue(bell.isOn)
        XCTAssertEqual(bell.wait(.hello) { true }, .reached)
        XCTAssertEqual(line.sent.count, 1)

        // Nothing reached: the problem is said, and the next try waits for the gap.
        line.status = nil
        clock = clock.addingTimeInterval(120)
        XCTAssertEqual(bell.wait(.access) { true }, .failed(PhoneProblem.unreachable.localizedDescription))
    }

    func testAddingAPhoneShowsTheCodeThenTheNumberAndAllowsIt() throws {
        let phones = try keepPhones([], in: dir, line: line)
        let store = bucket! as SyncStore
        let model = PhoneModel(phones) { (store: store, host: "passrat.example.workers.dev") }
        var closed = 0
        let stage = Stage(AddPhoneView(model: model, close: { closed += 1 }))
        XCTAssertTrue(stage.has("Alerts on a phone"))
        XCTAssertFalse(stage.isEnabled("Make QR Code"), "a phone needs a name first")
        stage.type("   ", in: 0)
        XCTAssertFalse(stage.isEnabled("Make QR Code"), "a blank name doesn't count")

        stage.type("My iPhone", in: 0)
        stage.press("Make QR Code")
        XCTAssertTrue(stage.wait { model.code != nil })
        XCTAssertTrue(model.code?.hasPrefix("https://passrat.example.workers.dev/phone#") ?? false)
        XCTAssertTrue(stage.wait { stage.has("Scan this with My iPhone") })
        XCTAssertTrue(stage.has("QR code for phone alerts"))
        XCTAssertTrue(stage.has("Then tap Turn On Alerts on the phone. A number appears here. The code works for one phone, for 15 minutes."))
        XCTAssertFalse(stage.isEnabled("Make QR Code"), "the code is already there")

        // Nothing has answered yet, so there is no number to compare.
        model.look(); XCTAssertNil(model.number)
        let invite = try XCTUnwrap(phones.waiting)
        bucket.files["phone-\(invite.id).bin"] = try answerToCode(invite)
        model.look()
        XCTAssertTrue(stage.wait { model.number != nil })
        XCTAssertEqual(model.number?.count, 7)
        XCTAssertTrue(stage.wait { stage.has("Is this your phone?") })
        XCTAssertTrue(stage.has("Allow it only when My iPhone shows the same number."))
        stage.press("Allow…")
        XCTAssertTrue(stage.wait { closed == 1 })
        XCTAssertEqual(model.note, "My iPhone gets alerts now. The first one is on its way.")
        XCTAssertEqual(phones.all.map(\.name), ["My iPhone"])
        XCTAssertEqual(line.sent.count, 1, "the first alert is sent when the phone is saved")
        XCTAssertNil(model.code)
    }

    func testAPhoneThatWasNotApprovedOrSentAGarbageAnswerIsRefused() throws {
        let phones = try keepPhones([], in: dir, line: line)
        let store = bucket! as SyncStore
        let model = PhoneModel(phones) { (store: store, host: "passrat.example.workers.dev") }
        model.makeCode("My iPhone")
        XCTAssertTrue(wait { model.code != nil })
        let invite = try XCTUnwrap(phones.waiting)
        bucket.files["phone-\(invite.id).bin"] = try answerToCode(invite)
        model.look()
        XCTAssertTrue(wait { model.number != nil })

        // The person says no on the Mac: the phone is not added.
        var closed = 0
        approves = false
        let stage = Stage(AddPhoneView(model: model, close: { closed += 1 }, name: "My iPhone"))
        stage.press("Allow…")
        XCTAssertTrue(stage.wait { stage.has(PassRatError.notApproved.localizedDescription) })
        XCTAssertTrue(phones.all.isEmpty); XCTAssertEqual(closed, 0)
        XCTAssertNotNil(model.number, "the number stays for another try")
        approves = true

        // A garbage answer for the code ends the code, and says why. A new window starts without the old number.
        let fresh = PhoneModel(phones) { (store: store, host: "passrat.example.workers.dev") }
        fresh.makeCode("Second")
        XCTAssertTrue(wait { fresh.code != nil })
        bucket.files["phone-\(try XCTUnwrap(phones.waiting).id).bin"] = Data(repeating: 9, count: 300)
        fresh.look()
        XCTAssertTrue(wait { fresh.code == nil })
        XCTAssertEqual(fresh.note, PhoneProblem.badAnswer.localizedDescription)

        // A code that was cancelled on this Mac is too old now.
        let late = PhoneModel(phones) { (store: store, host: "passrat.example.workers.dev") }
        late.makeCode("Third")
        XCTAssertTrue(wait { late.code != nil })
        try phones.cancel(store: store)
        late.look()
        XCTAssertNil(late.code)
        XCTAssertEqual(late.note, PhoneProblem.tooOld.localizedDescription)
    }

    func testAPhoneCodeThatCannotBeMadeSaysWhy() throws {
        let phones = try keepPhones([], in: dir, line: line)
        let model = PhoneModel(phones) { throw StoreProblem.noKey }
        model.makeCode("My iPhone")
        XCTAssertTrue(wait { !model.note.isEmpty })
        XCTAssertEqual(model.note, StoreProblem.noKey.localizedDescription)
        XCTAssertNil(model.code)
        XCTAssertFalse(model.busy)
    }

    func testThePhoneBoxListsTheTestsAndRemovesAPhone() throws {
        let (phone, _) = madePhone()
        let phones = try keepPhones([phone], in: dir, line: line)
        let store = bucket! as SyncStore
        let model = PhoneModel(phones) { (store: store, host: "passrat.example.workers.dev") }
        var added = 0
        let stage = Stage(PhoneBox(model: model, add: { added += 1 }))
        XCTAssertTrue(stage.has("Phone alerts")); XCTAssertTrue(stage.has("My iPhone"))
        XCTAssertTrue(stage.has("can answer questions"), "it was added with its passkey")
        stage.press("Add Phone…")
        XCTAssertEqual(added, 1)

        stage.press("Send Test Alert")
        XCTAssertTrue(stage.wait { model.note == "Sent. The alert should show within a few seconds." })
        XCTAssertEqual(line.sent.count, 1)
        XCTAssertTrue(stage.has("Sent. The alert should show within a few seconds."))

        line.status = nil
        stage.press("Send Test Alert")
        XCTAssertTrue(stage.wait { stage.has("My iPhone: \(PhoneProblem.unreachable.localizedDescription)") })

        stage.press("Remove")
        XCTAssertTrue(stage.wait { phones.all.isEmpty })
        XCTAssertEqual(model.note, "My iPhone gets no more alerts from this Mac.")
        XCTAssertTrue(stage.wait { stage.has("Get an alert on your phone when Claude or a device waits for you") })
    }

    func testStoppingTheCodeEndsItOnTheBucketToo() throws {
        let phones = try keepPhones([], in: dir, line: line)
        let store = bucket! as SyncStore
        let model = PhoneModel(phones) { (store: store, host: "passrat.example.workers.dev") }
        model.makeCode("My iPhone")
        XCTAssertTrue(wait { model.code != nil })
        XCTAssertTrue(bucket.files.keys.contains { $0.hasPrefix("phone-") })
        model.stop()
        XCTAssertNil(model.code); XCTAssertNil(model.number)
        XCTAssertTrue(wait { !self.bucket.files.keys.contains { $0.hasPrefix("phone-") } })
        XCTAssertNil(phones.waiting)
    }

    /// A phone that waits for approval, with the number on both sides.
    private func waiting(_ phones: Phones, _ place: @escaping () throws -> SyncStore) throws -> PhoneModel {
        let model = PhoneModel(phones) { (store: try place(), host: "passrat.example.workers.dev") }; model.makeCode("My iPhone"); XCTAssertTrue(wait { model.code != nil })
        let invite = try XCTUnwrap(phones.waiting); bucket.files["phone-\(invite.id).bin"] = try answerToCode(invite); return model
    }

    func testTheWindowLooksForThePhoneByItself() throws {
        hurry(); let model = try waiting(try keepPhones([], in: dir, line: line)) { self.bucket }, stage = Stage(AddPhoneView(model: model, close: {}, name: "My iPhone")); XCTAssertTrue(stage.wait { stage.has("Is this your phone?") })
    }

    func testAnApprovalWithoutAConnectionStartsAgain() throws {
        struct Offline: Error {}
        var online = true; let phones = try keepPhones([], in: dir, line: line), model = try waiting(phones) { if online { return self.bucket }; throw Offline() }
        // Nothing to allow yet, and a look without a connection says nothing.
        model.allow("My iPhone") { XCTFail("nothing to allow") }; online = false; model.look(); RunLoop.main.run(until: Date().addingTimeInterval(0.3)); XCTAssertNotNil(model.code); XCTAssertEqual(model.note, "")
        online = true; model.look(); XCTAssertTrue(wait { model.number != nil }); online = false
        model.allow("My iPhone") { XCTFail("not added") }; XCTAssertTrue(wait { !model.busy }); XCTAssertNil(model.code); XCTAssertNil(model.number); XCTAssertFalse(model.note.isEmpty); XCTAssertTrue(phones.all.isEmpty)
    }

    func testAWindowThatClosesWhileItLooksShowsNoNumber() throws {
        let model = try waiting(try keepPhones([], in: dir, line: line)) { self.bucket }; model.look(); model.stop(); RunLoop.main.run(until: Date().addingTimeInterval(0.3)); XCTAssertNil(model.number); XCTAssertNil(model.code)
    }

    func testAPhoneIsAddedAlsoWhenItsFirstAlertFails() throws {
        let phones = try keepPhones([], in: dir, line: line), model = try waiting(phones) { self.bucket }; model.look(); XCTAssertTrue(wait { model.number != nil })
        line.status = nil; var done = false; model.allow("My iPhone") { done = true }; XCTAssertTrue(wait { done }); XCTAssertEqual(phones.all.count, 1); XCTAssertTrue(model.note.hasPrefix("My iPhone is added, but its first alert didn't go out."))
    }

    func testAnApprovalAfterTheWindowIsGoneTellsNobody() throws {
        var answer: ((Bool) -> Void)?; Surroundings.approve = { _, _, done in answer = done }
        var model: PhoneModel? = try waiting(try keepPhones([], in: dir, line: line)) { self.bucket }; model?.look(); XCTAssertTrue(wait { model?.number != nil })
        model?.allow("My iPhone") { XCTFail("nobody to tell") }; weak var gone = model; model = nil; XCTAssertTrue(wait { gone == nil }); XCTAssertTrue(wait { answer != nil }); answer?(false); RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }
}
