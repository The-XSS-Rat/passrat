import CryptoKit
import XCTest
@testable import PassRat
@testable import PassRatCore

/// Devices: serial keys, the devices that joined, what each may open, and the new serial key window.
final class PeopleViewTests: AppCase {
    private var line: DeviceLine!

    override func setUpWithError() throws {
        try super.setUpWithError()
        line = DeviceLine(bucket)
    }

    private func idleJoin() throws -> JoinModel {
        let directory = dir.appendingPathComponent("this-mac-as-device")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vault = try Vault(directory: directory, key: SoftKey(), name: "Device")
        return JoinModel(Member(directory: directory, vault: vault, syncKey: P256.KeyAgreement.PrivateKey(), tokens: DeviceTokens(), files: true) { _ in self.line })
    }

    func testWithoutAWorkerThePeopleWindowSaysWhatComesFirst() throws {
        let join = try idleJoin()
        let stage = Stage(PeopleView(model: share, join: join, app: model))
        XCTAssertTrue(stage.has("Got a serial key from another device? Use it here to get what is shared with this Mac."))
        XCTAssertTrue(stage.has("This needs your vault to be in R2. Move it there under Storage first."))
        XCTAssertFalse(stage.isEnabled("New Serial Key…"))

        // A bad serial key is said, and Cancel puts the box back.
        stage.press("Use a Serial Key…")
        stage.type("nope", in: 0)
        stage.press("Use Key")
        XCTAssertTrue(stage.wait { stage.has(MemberProblem.badSerial.errorDescription ?? "") })
        stage.press("Cancel")
        XCTAssertTrue(stage.wait { stage.has("Use a Serial Key…") })
    }

    func testWithAWorkerAnEmptyListOffersANewKeyAndTheAlertsBox() throws {
        try moveToCloud()
        let join = try idleJoin()
        share.phones = PhoneModel(try keepPhones([], in: dir, line: StubLine())) { throw StoreProblem.noKey }
        var asked = 0
        model.newSerial = { asked += 1 }
        let stage = Stage(PeopleView(model: share, join: join, app: model))
        XCTAssertTrue(stage.has("No devices yet"))
        XCTAssertTrue(stage.has("Phone alerts"), "the alerts box is under Devices once a Worker is there")
        XCTAssertFalse(stage.has("Got a serial key from another device?"), "a Mac with a Worker doesn't need a key to join")
        stage.press("New Serial Key…")
        XCTAssertEqual(asked, 1)
    }

    func testASerialKeyIsCancelledAndADeviceIsAllowedEditedAndRemoved() throws {
        try moveToCloud()
        let join = try idleJoin()
        var serial = ""
        share.makeSerial("My iPhone", [Sharing.logins], edits: false) { serial = $0 }
        XCTAssertTrue(wait { !serial.isEmpty })
        let stage = Stage(PeopleView(model: share, join: join, app: model))
        XCTAssertTrue(stage.has("My iPhone")); XCTAssertTrue(stage.has("Not used yet. Works until"))
        XCTAssertTrue(stage.has("Code "))
        stage.press("Cancel Key")
        XCTAssertTrue(stage.wait { self.share.state.serials.isEmpty })
        XCTAssertTrue(stage.wait { stage.has("No devices yet") })

        // A new key for a device that uses it: the number shows, and Allow lets it in.
        share.makeSerial("My iPhone", [Sharing.logins], edits: false) { serial = $0 }
        XCTAssertTrue(wait { self.share.state.serials.count == 1 })
        let device = try joinDevice(serial, on: sharing, line: line, directory: dir.appendingPathComponent("iphone"))
        XCTAssertTrue(wait { self.share.sync(); self.sharing.sync(); return self.share.state.serials.contains { $0.number != nil } })
        let number = try XCTUnwrap(share.state.serials.first?.number)
        XCTAssertTrue(stage.wait { stage.has(number) })
        XCTAssertTrue(stage.has("Allow it only when My iPhone shows the same number. If it isn't with you, ask by phone or in person."))
        stage.press("Allow…")
        XCTAssertTrue(wait { !self.service.vault.people.isEmpty })
        model.reload()
        XCTAssertTrue(stage.wait { stage.has("All logins") })
        XCTAssertTrue(stage.has("Device "))
        XCTAssertNil(share.state.serials.first)
        try device.member.sync()
        XCTAssertEqual(device.member.state, .joined)

        // Editing what the device may open: a device that may change things says so.
        let person = try XCTUnwrap(service.vault.people.first)
        var closed = 0
        let edit = Stage(EditPersonView(model: share, app: model, person: person, close: { closed += 1 }))
        XCTAssertTrue(edit.has("What My iPhone may open"))
        edit.press("This device may add, change and delete what you share with it")
        XCTAssertTrue(edit.has("Only for your own device."))
        edit.press("All sign-in codes")
        XCTAssertFalse(edit.has("It can add logins only when you share all logins."))
        edit.press("Save…")
        XCTAssertTrue(edit.wait { closed == 1 })
        XCTAssertTrue(try XCTUnwrap(service.vault.people.first).mayEdit)
        XCTAssertEqual(service.vault.people.first?.shared, [Sharing.codes, Sharing.logins]); model.reload(); XCTAssertTrue(stage.wait { stage.has("All sign-in codes") })
        XCTAssertTrue(asked.last?.hasPrefix("let My iPhone add, change and delete") ?? false)

        // Removing asks first.
        stage.press("Remove…")
        stage.press("Cancel")
        XCTAssertEqual(service.vault.people.count, 1)
        stage.press("Remove…")
        stage.press("Remove")
        XCTAssertTrue(wait { self.service.vault.people.isEmpty })
    }

    func testANewSerialKeyNeedsANameAndAShareAndCanBeCopied() throws {
        try moveToCloud()
        var closed = 0
        let stage = Stage(NewSerialView(model: share, app: model, close: { closed += 1 }))
        XCTAssertTrue(stage.has("New serial key"))
        XCTAssertFalse(stage.isEnabled("Make Key"))
        stage.type("Sam", in: 0)
        XCTAssertFalse(stage.isEnabled("Make Key"), "nothing shared yet")
        stage.press("All sign-in codes")
        XCTAssertTrue(stage.isEnabled("Make Key"), "codes alone can be shared")
        XCTAssertTrue(stage.has("share them only with your own"))
        stage.press("All sign-in codes")
        XCTAssertFalse(stage.isEnabled("Make Key"))
        stage.press("All of Backend")
        XCTAssertTrue(stage.isEnabled("Make Key"))
        stage.press("This device may add, change and delete what you share with it")
        XCTAssertTrue(stage.has("It can add logins only when you share all logins."))
        stage.press("Make Key")
        XCTAssertTrue(stage.wait { stage.has("Serial key for Sam") })
        XCTAssertTrue(stage.has("QR code of the serial key"))
        XCTAssertTrue(stage.has("The key works for one device, once, within 7 days.") == false)
        XCTAssertTrue(stage.has("Scan the code in PassRat on the iPhone"))
        XCTAssertFalse(stage.has("New serial key"))

        stage.press("Copy")
        XCTAssertTrue(stage.has("Copied"))
        let copied = Surroundings.board.string(forType: .string) ?? ""
        XCTAssertTrue(copied.hasPrefix("PR1"), "the key is on the clipboard for the person to paste"); XCTAssertEqual(self.copied, [.currentHostOnly])
        stage.press("Close")
        XCTAssertEqual(closed, 1)
    }

    func testAPersonWithoutEditsIsSummarizedByWhatIsShared() throws {
        try moveToCloud()
        // Shared as a whole: the other device of this person only gets all logins.
        var serial = ""
        share.makeSerial("My iPhone", [Sharing.logins], edits: false) { serial = $0 }
        XCTAssertTrue(wait { !serial.isEmpty })
        _ = try joinDevice(serial, on: sharing, line: line, directory: dir.appendingPathComponent("iphone"))
        XCTAssertTrue(wait { self.share.sync(); self.sharing.sync(); return self.share.state.serials.first?.number != nil })
        share.allow(try XCTUnwrap(share.state.serials.first))
        XCTAssertTrue(wait { !self.service.vault.people.isEmpty })
        model.reload()
        let stage = Stage(PeopleView(model: share, join: try idleJoin(), app: model))
        XCTAssertTrue(stage.has("All logins"))
        XCTAssertFalse(stage.has("Nothing shared"))
        XCTAssertTrue(stage.has("May add, change and delete") == false)
    }

    func testTheEditSheetSaysWhatWentWrong() throws {
        try moveToCloud(); var serial = ""; share.makeSerial("Sam", [Sharing.logins], edits: false) { serial = $0 }; wait { !serial.isEmpty }
        _ = try joinDevice(serial, on: sharing, line: line, directory: dir.appendingPathComponent("sam")); wait { self.share.sync(); return self.share.state.serials.contains { $0.number != nil } }
        share.allow(try XCTUnwrap(share.state.serials.first)); wait { !self.vault.people.isEmpty }; model.reload()
        let stage = Stage(PeopleView(model: share, join: try idleJoin(), app: model)); share.note = "Made up"; XCTAssertTrue(stage.wait { stage.has("Made up") })
        stage.press("Edit…"); let form = try stage.sheet(); approves = false; form.press("Save…"); XCTAssertTrue(form.wait { form.has(PassRatError.notApproved.localizedDescription) })
        approves = true; form.close(with: "Save…")
    }

    func testANewSerialKeySaysWhatWentWrong() throws {
        try moveToCloud(); let stage = Stage(NewSerialView(model: share, app: model, close: {})); share.note = "Made up"; XCTAssertTrue(stage.wait { stage.has("Made up") })
    }

    func testWhatIsSharedCanBeTakenBackAndTooMuchTextMakesNoCode() throws {
        try moveToCloud(); let stage = Stage(NewSerialView(model: share, app: model, close: {}, name: "Sam")); stage.press("All of Backend"); XCTAssertTrue(stage.isEnabled("Make Key"))
        stage.press("All of Backend"); XCTAssertFalse(stage.isEnabled("Make Key"))
        XCTAssertNotNil(qrCode("made up")); XCTAssertNil(qrCode(String(repeating: "a", count: 5000)))
    }

    func testTheSignUpInboxCanBeTurnedOffForADevice() throws {
        try moveToCloud(); let sentence = "This device can read every mail in the sign-up inbox, and so reset the accounts registered with it."
        XCTAssertFalse(Stage(NewSerialView(model: share, app: model, close: {}, name: "Sam")).has(sentence), "only while this Mac has the inbox")
        try service.mailbox!.turnOn(store: bucket)
        // For a new key: on from the start, and by itself it isn't something to share.
        let new = Stage(NewSerialView(model: share, app: model, close: {}, name: "Sam")); XCTAssertTrue(new.has(sentence))
        new.press("Sign-up inbox"); XCTAssertTrue(new.wait { new.has("This device can't read the sign-up inbox.") }); XCTAssertFalse(new.isEnabled("Make Key"))
        new.press("All of Backend"); XCTAssertTrue(new.isEnabled("Make Key")); new.press("Sign-up inbox"); XCTAssertTrue(new.wait { new.has(sentence) })

        var serial = ""; share.makeSerial("Sam", [Sharing.logins], edits: false) { serial = $0 }; wait { !serial.isEmpty }
        _ = try joinDevice(serial, on: sharing, line: line, directory: dir.appendingPathComponent("sam")); wait { self.share.sync(); return self.share.state.serials.contains { $0.number != nil } }
        // Said before the device is let in.
        let stage = Stage(PeopleView(model: share, join: try idleJoin(), app: model)); XCTAssertTrue(stage.has("It may then also read every mail in the sign-up inbox"))
        stage.press("Allow…"); wait { !self.vault.people.isEmpty }; model.reload(); XCTAssertEqual(vault.mailReaders.count, 1); XCTAssertTrue(stage.wait { stage.has("All logins, and Sign-up inbox") })
        stage.press("Edit…"); let form = try stage.sheet(); XCTAssertTrue(form.has(sentence)); form.press("Sign-up inbox"); form.close(with: "Save…")
        XCTAssertEqual(vault.people.first?.shared, [Sharing.logins, Sharing.noMailbox]); XCTAssertEqual(vault.mailReaders, []); model.reload(); XCTAssertTrue(stage.wait { !stage.has("Sign-up inbox") }); XCTAssertTrue(stage.has("All logins")); XCTAssertFalse(stage.has("no-mailbox"))
    }

    func testADeviceThatIsLeftOutOfTheInboxIsSaid() throws {
        try moveToCloud(); try service.mailbox!.turnOn(store: bucket); try fillInbox(51); let people = vault.people.sorted { $0.id < $1.id }
        func text(_ person: Person?) -> Stage { Stage(MailboxChoice(app: model, person: person, shared: .constant([]))) }
        for person in [people[50], nil] { XCTAssertTrue(text(person).has("Only 50 devices can read the sign-up inbox")); XCTAssertFalse(text(person).has("This device can read every mail")) }
        XCTAssertTrue(text(people[49]).has("This device can read every mail"))
    }
}
