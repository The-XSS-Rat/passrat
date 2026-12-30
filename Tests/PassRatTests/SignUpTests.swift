import ApplicationServices
import LocalAuthentication
import XCTest
@testable import PassRat
@testable import PassRatCore

/// A made-up Chrome window with the pages it shows, as FillerTests makes them. Every element is the handle of an app that doesn't exist.
private final class Page {
    private var facts: [AXUIElement: [String: CFTypeRef]] = [:]
    private var last: pid_t = 900_000
    /// What was put in the password boxes, and whether the page takes it.
    var typed: [String] = [], refuse = false
    let app = AXUIElementCreateApplication(42)

    var screen: Filler.Screen {
        .init(value: { self.facts[$0]?[$1] }, set: { element, name, value in
            guard !self.refuse else { return false }
            if name == kAXValueAttribute, let text = value as? String { self.typed.append(text) }
            let dots = String(repeating: "•", count: (value as? String)?.utf16.count ?? 0) as CFString
            self.facts[element, default: [:]][name] = name == kAXValueAttribute ? (dots as CFTypeRef) : value
            return true
        }, pause: { _ in })
    }
    func make(_ facts: [String: Any], _ inside: [AXUIElement] = []) -> AXUIElement {
        last += 1
        let element = AXUIElementCreateApplication(last)
        self.facts[element] = facts.mapValues { $0 as CFTypeRef }
        self.facts[element]![kAXChildrenAttribute] = inside as CFArray
        return element
    }
    func page(_ address: String, _ inside: [AXUIElement] = []) -> AXUIElement {
        make([kAXRoleAttribute: "AXWebArea", kAXURLAttribute: URL(string: address)!], inside)
    }
    /// A password box, with the class the extension puts on the boxes it means.
    func box(_ mark: String? = nil) -> AXUIElement {
        var size = CGSize(width: 200, height: 30)
        return make([kAXRoleAttribute: kAXTextFieldRole, kAXSubroleAttribute: kAXSecureTextFieldSubrole, kAXSizeAttribute: AXValueCreate(.cgSize, &size)!, "AXDOMClassList": mark.map { [$0] } ?? []])
    }
    func show(_ windows: [AXUIElement]) { facts[app, default: [:]][kAXWindowsAttribute] = windows as CFArray }
}

final class SignUpTests: AppCase {
    private let page = Page()
    private let mark = "passrat-" + String(repeating: "a", count: 32)
    private var shown: [SignUpAsk] = []
    /// What the person picks in the window.
    private var choice: SignUpChoice? = SignUpChoice(username: "rat@new.example")

    override func setUpWithError() throws {
        try super.setUpWithError()
        Surroundings.filler = { _ in Filler(shellOrigins: [], screen: self.page.screen) }
        mayFill = true; browserPID = 42
        service.askSignUp = { [unowned self] in shown.append($0); return choice }
    }

    private func request(_ action: String, site: String = "https://new.example/signup", username: String = "", fields: [String]? = nil, mark: String? = nil, length: Int? = nil) -> Request {
        Request(action: action, site: site, username: username, from: "Chrome", fields: fields, mark: mark, length: length)
    }
    /// The page is in the window with one password box, or with none.
    private func openPage(_ address: String = "https://new.example/signup", box: Bool = true) {
        page.show([page.page(address, box ? [page.box(mark)] : [])])
    }
    private func tick(_ stage: Stage, _ prefix: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let box = stage.buttons.first(where: { $0.words.first?.hasPrefix(prefix) == true }) else { return XCTFail("no box \(prefix)", file: file, line: line) }
        box.press(); stage.settle()
    }
    private func saved(_ site: String, _ username: String) -> Login? { vault.list().first { $0.site == site && $0.username == username } }
    private func passwordOf(_ login: Login) throws -> String { try vault.openPassword(id: login.id, context: LAContext()).password }

    // MARK: Chrome's request

    func testNothingIsAskedWhenTheFormCannotBeFilled() {
        XCTAssertEqual(service.handle(request("create", username: "rat@new.example", mark: mark), fromChrome: true).code, "noPage")
        page.show([page.page("https://new.example/signup")])
        XCTAssertEqual(service.handle(request("create", username: "rat@new.example", mark: mark), fromChrome: true).code, "noField")
        openPage(); mayFill = false
        XCTAssertEqual(service.handle(request("create", username: "rat@new.example", mark: mark), fromChrome: true).code, "notAllowed")
        mayFill = true; browserPID = nil
        XCTAssertEqual(service.handle(request("create", username: "rat@new.example", mark: mark), fromChrome: true).code, "noBrowser")
        XCTAssertTrue(shown.isEmpty); XCTAssertNil(saved("https://new.example", "rat@new.example"))
    }

    func testCreateSavesTheLoginAndFillsItsPassword() throws {
        openPage()
        let reply = service.handle(request("create", username: "rat@new.example", mark: mark), fromChrome: true)
        XCTAssertTrue(reply.ok); XCTAssertEqual(reply.username, "rat@new.example")
        let login = try XCTUnwrap(saved("https://new.example", "rat@new.example"))
        let typed = try XCTUnwrap(page.typed.last)
        XCTAssertEqual(typed.count, 24)
        XCTAssertEqual(try passwordOf(login), typed, "the page gets the password that was saved")
        XCTAssertEqual(shown.first?.kind, .create); XCTAssertEqual(shown.first?.password, true)
        XCTAssertEqual(service.log.all.last?.what, "New login for rat@new.example on https://new.example")
    }

    func testRegisterSavesWithPasswordAndSendsOnlyWhatWasChosen() throws {
        openPage()
        choice = SignUpChoice(username: "rat@new.example", details: ["email": "rat@example.com", "city": "Made-up city", "phone": "not asked"])
        let reply = service.handle(request("register", fields: ["email", "city"], mark: mark), fromChrome: true)
        XCTAssertTrue(reply.ok); XCTAssertEqual(reply.details, ["email": "rat@example.com", "city": "Made-up city"])
        XCTAssertEqual(shown.first?.kind, .register)
        XCTAssertNotNil(saved("https://new.example", "rat@new.example"))
    }

    func testAssignChangesThePasswordAndKeepsTheOldOne() throws {
        openPage("https://mail.example/login")
        let mail = try XCTUnwrap(saved("https://mail.example", "rat@example.com"))
        choice = SignUpChoice(login: mail.id)
        let reply = service.handle(request("assign", site: "https://mail.example/login", mark: mark), fromChrome: true)
        XCTAssertTrue(reply.ok); XCTAssertNil(reply.username)
        let now = try XCTUnwrap(saved("https://mail.example", "rat@example.com"))
        XCTAssertEqual(try passwordOf(now), page.typed.last); XCTAssertNotEqual(try passwordOf(now), "pw-1")
        let kept = try XCTUnwrap(vault.list().first { $0.title.hasPrefix("Old password") })
        XCTAssertEqual(try passwordOf(kept), "pw-1", "the old password stays under Logins")
        XCTAssertEqual(shown.first?.kind, .assign)
    }

    func testAssignRefusesAMissingLoginAndNeedsApproval() throws {
        openPage("https://mail.example/login")
        let mail = try XCTUnwrap(saved("https://mail.example", "rat@example.com"))
        choice = SignUpChoice(login: "missing")
        XCTAssertEqual(service.handle(request("assign", site: "https://mail.example/login", mark: mark), fromChrome: true).code, "notFound")
        choice = SignUpChoice(login: mail.id); approves = false
        XCTAssertEqual(service.handle(request("assign", site: "https://mail.example/login", mark: mark), fromChrome: true).code, "notApproved")
        XCTAssertEqual(try passwordOf(mail), "pw-1"); XCTAssertTrue(page.typed.isEmpty)
    }

    func testCreateRefusesAnExistingLoginAndAnUnusableName() {
        openPage("https://mail.example/signup")
        choice = SignUpChoice(username: "rat@example.com")
        XCTAssertEqual(service.handle(request("create", site: "https://mail.example/signup", mark: mark), fromChrome: true).code, "exists")
        choice = SignUpChoice(username: "bad\u{202E}name")
        XCTAssertEqual(service.handle(request("create", site: "https://mail.example/signup", mark: mark), fromChrome: true).code, "notSaved")
        XCTAssertTrue(page.typed.isEmpty); XCTAssertEqual(vault.list().count, 2)
    }

    /// The login is saved even when the page won't take the password, and the person is told it wasn't filled.
    func testPageThatRefusesTheTypingStillKeepsTheLogin() throws {
        openPage(); page.refuse = true
        let reply = service.handle(request("create", username: "rat@new.example", mark: mark), fromChrome: true)
        XCTAssertFalse(reply.ok); XCTAssertEqual(reply.code, "savedNotFilled")
        let login = try XCTUnwrap(saved("https://new.example", "rat@new.example"))
        XCTAssertEqual(service.log.all.last?.what, "New login for rat@new.example on https://new.example (saved, not filled)")
        XCTAssertEqual(try passwordOf(login).count, 24)
    }

    /// The page changes while the window is open: nothing is saved.
    func testPageThatChangesWhileAskingIsRefused() {
        service.askSignUp = { [unowned self] in
            shown.append($0); page.show([page.page("https://new.example/signup")])
            return SignUpChoice(username: "rat@new.example")
        }
        openPage()
        XCTAssertEqual(service.handle(request("create", username: "rat@new.example", mark: mark), fromChrome: true).code, "noField")
        XCTAssertEqual(shown.count, 1); XCTAssertNil(saved("https://new.example", "rat@new.example"))
    }

    func testCancelledWindowSavesNothing() {
        service.askSignUp = { [unowned self] in shown.append($0); return nil }
        openPage()
        XCTAssertEqual(service.handle(request("create", username: "rat@new.example", mark: mark), fromChrome: true).code, "cancelled")
        XCTAssertNil(saved("https://new.example", "rat@new.example")); XCTAssertTrue(page.typed.isEmpty)
    }

    func testAnotherSignUpWhileOneFillsIsRefused() {
        openPage()
        service.filling.lock(); defer { service.filling.unlock() }
        XCTAssertEqual(service.handle(request("create", username: "rat@new.example", mark: mark), fromChrome: true).code, "busy")
        XCTAssertEqual(shown.count, 1); XCTAssertNil(saved("https://new.example", "rat@new.example"))
    }

    /// The length asked for is kept between 12 and 24.
    func testPasswordLengthIsKeptBetween12And24() {
        openPage()
        for (index, length) in [nil, 5, 99, 16].enumerated() {
            choice = SignUpChoice(username: "rat\(index)@new.example")
            _ = service.handle(request("create", username: "rat\(index)@new.example", mark: mark, length: length), fromChrome: true)
            XCTAssertEqual(page.typed.last?.count, [24, 12, 24, 16][index], "length \(String(describing: length))")
        }
    }

    // MARK: The sign-up window

    private func view(_ kind: SignUpAsk.Kind, page url: String = "https://mail.example", username: String = "", fields: [Registration.Kind] = [.email, .givenName], password: Bool = true, info: Registration? = nil, edited: @escaping () -> Void = {}, answers: @escaping (SignUpChoice?) -> Void) -> Stage {
        Stage(SignUpView(service: service, ask: SignUpAsk(kind: kind, page: url, username: username, fields: fields, password: password), edit: edited, answer: answers, info: info))
    }

    func testAssignSavesTheLoginOfThisSite() throws {
        let mail = try XCTUnwrap(saved("https://mail.example", "rat@example.com"))
        var answers: [SignUpChoice?] = []
        let stage = view(.assign, username: "rat@example.com") { answers.append($0) }
        XCTAssertTrue(stage.has("Which login gets a new password?"))
        XCTAssertTrue(stage.has("The password it has now stays under Logins as “Old password”, in case the site doesn't take the new one."))
        XCTAssertFalse(stage.has("This login is for"))
        stage.press("Save and Fill")
        XCTAssertEqual(answers, [SignUpChoice(login: mail.id)])
    }

    /// Chooses the row of the list that has this text in it, as a click does. The rows are not exposed as rows, so the list is asked directly.
    private func select(_ stage: Stage, _ text: String) -> Bool {
        func tables(_ view: NSView) -> [NSTableView] { ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables) }
        func deep(_ element: Stage.Element) -> [String] { element.words + element.children.flatMap(deep) }
        guard let list = stage.window.contentView.flatMap({ tables($0).first }) else { return false }
        guard let row = (0..<list.numberOfRows).first(where: { row in (0..<list.numberOfColumns).contains { column in
            list.view(atColumn: column, row: row, makeIfNecessary: true).map { deep(Stage.Element(node: $0)).contains(text) } ?? false } }) else { return false }
        list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false); stage.settle()
        return true
    }

    func testAssignWarnsAboutALoginForAnotherSite() {
        var answers: [SignUpChoice?] = []
        let stage = view(.assign, page: "https://new.example") { answers.append($0) }
        XCTAssertFalse(stage.isEnabled("Save and Fill"), "nothing is chosen yet")
        XCTAssertTrue(stage.has("https://bank.example"))
        XCTAssertTrue(select(stage, "https://bank.example"))
        XCTAssertTrue(stage.has("This login is for https://bank.example, not for this page."))
        XCTAssertTrue(stage.isEnabled("Save and Fill"))
        stage.type("bank", in: 0)
        XCTAssertTrue(stage.has("https://bank.example")); XCTAssertFalse(stage.has("https://mail.example"))
    }

    func testTickingADetailAgainSendsIt() throws {
        var info = Registration(); info[.email] = "rat@example.com"; info[.givenName] = "Test"
        try vault.saveRegistration(info)
        var answers: [SignUpChoice?] = []
        let stage = view(.register, password: false, info: info) { answers.append($0) }
        tick(stage, "Email: "); tick(stage, "Email: ")
        stage.press("Fill")
        XCTAssertEqual(answers, [SignUpChoice(username: "rat@example.com", details: ["email": "rat@example.com", "givenName": "Test"])])
    }

    /// The vault can't be written, so nothing is saved and nothing is said to be saved.
    func testRegistrationIsNotSavedWhenTheVaultCannotBeWritten() throws {
        let stage = Stage(RegistrationView(service: service))
        stage.press("Unlock…")
        XCTAssertTrue(stage.wait { stage.fields.count == Registration.Kind.typed.count })
        stage.type("rat@example.com", in: 0)
        try FileManager.default.removeItem(at: dir)
        stage.press("Save")
        XCTAssertFalse(stage.has("Saved."))
        XCTAssertTrue(try service.vault.openRegistration(context: LAContext()).isEmpty)
    }

    func testNewLoginNeedsANameNotTakenHere() throws {
        var answers: [SignUpChoice?] = []
        let stage = view(.create, username: "") { answers.append($0) }
        stage.type("rat@example.com", in: 0)
        XCTAssertTrue(stage.has("There is already a login with this username here.")); XCTAssertFalse(stage.isEnabled("Save and Fill"))
        stage.type("rat@new.example", in: 0)
        XCTAssertFalse(stage.has("There is already a login with this username here.")); XCTAssertTrue(stage.isEnabled("Save and Fill"))
        XCTAssertTrue(stage.has("The login is saved right away, so the password can't get lost."))
        stage.press("Save and Fill")
        XCTAssertEqual(answers, [SignUpChoice(username: "rat@new.example")])
    }

    func testMakeOneFillsARandomName() {
        let stage = view(.create, page: "https://new.example", username: "") { _ in }
        stage.press("Make One")
        let name = stage.fields[0].stringValue
        XCTAssertNotNil(name.wholeMatch(of: #/[a-z]+-[a-z]+-[0-9]{4}/#), name)
        XCTAssertTrue(stage.isEnabled("Save and Fill"))
    }

    func testLookAlikeAddressIsWarnedAndCancelAnswersNothing() {
        var answers: [SignUpChoice?] = []
        let stage = view(.create, page: "https://xn--bcher-kva.example", username: "rat") { answers.append($0) }
        XCTAssertTrue(stage.has("This address uses look-alike or foreign letters. Make sure it is the real site."))
        stage.press("Cancel")
        XCTAssertEqual(answers.count, 1); XCTAssertNil(answers[0])
    }

    /// The registration is locked until the person unlocks it, and then only what is ticked goes to the page.
    func testRegistrationUnlocksAndOnlyTickedDetailsGo() throws {
        var info = Registration(); info[.email] = "rat@example.com"; info[.givenName] = "Test"; info[.familyName] = "Rat"
        try vault.saveRegistration(info)
        var answers: [SignUpChoice?] = []
        let stage = view(.register, password: false) { answers.append($0) }
        XCTAssertTrue(stage.has("Your registration information is locked."))
        stage.press("Unlock…")
        XCTAssertTrue(stage.wait { stage.has("Email: rat@example.com") })
        XCTAssertTrue(stage.has("The page gets only what is ticked:"))
        tick(stage, "Email: ")
        stage.press("Fill")
        XCTAssertEqual(answers, [SignUpChoice(username: "rat@example.com", details: ["givenName": "Test"])], "the account is the email, as the page asks for it")
    }

    func testFailedUnlockSaysNotUnlocked() {
        approves = false
        let stage = view(.register, password: false) { _ in }
        stage.press("Unlock…")
        XCTAssertTrue(stage.wait { stage.has("Not unlocked.") })
    }

    func testFormWithNothingForItsBoxesOffersNothing() throws {
        var info = Registration(); info[.email] = "rat@example.com"
        try vault.saveRegistration(info)
        let stage = view(.register, fields: [.city], password: false, info: info) { _ in }
        XCTAssertTrue(stage.has("PassRat has nothing for the boxes on this form.")); XCTAssertFalse(stage.isEnabled("Fill"))
    }

    func testEmptyRegistrationOffersToFillItIn() {
        var edits = 0
        let stage = view(.register, password: false, info: Registration(), edited: { edits += 1 }) { _ in }
        XCTAssertTrue(stage.has("There is no registration information yet."))
        stage.press("Fill It In…"); XCTAssertEqual(edits, 1)
        stage.press("I've Filled It In")
        XCTAssertTrue(stage.wait { stage.has("There is no registration information yet.") })
    }

    /// When the registration is already open, the window shows it at once, and closing it locks the window again.
    func testOpenRegistrationShowsAtOnceAndLocksWhenClosed() throws {
        var info = Registration(); info[.email] = "rat@example.com"
        try vault.saveRegistration(info)
        _ = try service.registration.open()
        let asks = asked.count
        let stage = view(.register, password: false) { _ in }
        XCTAssertTrue(stage.wait { stage.has("Email: rat@example.com") })
        XCTAssertEqual(asked.count, asks, "nothing asked again")
        service.registration.close()
        XCTAssertTrue(stage.wait { stage.has("Your registration information is locked.") })
    }

    func testCreateWithPasswordAddsTheAccountFromTheForm() throws {
        var info = Registration(); info[.email] = "rat@example.com"
        // The window opens the registration again, so it has to be the same one.
        try vault.saveRegistration(info)
        var answers: [SignUpChoice?] = []
        let stage = view(.register, page: "https://new.example", fields: [.email], password: true, info: info) { answers.append($0) }
        XCTAssertTrue(stage.has("Account to save, with a generated password"))
        stage.type("rat@new.example", in: 0)
        stage.press("Save and Fill")
        XCTAssertEqual(answers, [SignUpChoice(username: "rat@new.example", details: ["email": "rat@example.com"])])
    }

    // MARK: The registration page

    func testRegistrationPageIsLockedUntilUnlocked() {
        let stage = Stage(RegistrationView(service: service))
        XCTAssertTrue(stage.has("Locked")); XCTAssertTrue(stage.has("It is encrypted like your passwords. Claude and other agents can't ask for it."))
        stage.press("Unlock…")
        XCTAssertTrue(stage.wait { stage.fields.count == Registration.Kind.typed.count })
        XCTAssertFalse(stage.isEnabled("Save"), "nothing changed yet")
    }

    func testRegistrationSavesWhatIsTyped() throws {
        let stage = Stage(RegistrationView(service: service))
        stage.press("Unlock…")
        XCTAssertTrue(stage.wait { stage.fields.count == Registration.Kind.typed.count })
        stage.type("rat@example.com", in: 0); stage.type("Test", in: 2)
        XCTAssertTrue(stage.isEnabled("Save"))
        stage.press("Save")
        XCTAssertTrue(stage.has("Saved."))
        let info = try service.vault.openRegistration(context: LAContext())
        XCTAssertEqual(info[.email], "rat@example.com"); XCTAssertEqual(info[.givenName], "Test")
    }

    func testBadEmailKeepsSaveOff() {
        let stage = Stage(RegistrationView(service: service))
        stage.press("Unlock…")
        XCTAssertTrue(stage.wait { stage.fields.count == Registration.Kind.typed.count })
        stage.type("nope", in: 0)
        XCTAssertTrue(stage.has("Check the email address.")); XCTAssertFalse(stage.isEnabled("Save"))
    }

    func testLockClosesAtOnce() {
        let stage = Stage(RegistrationView(service: service))
        stage.press("Unlock…")
        XCTAssertTrue(stage.wait { stage.fields.count == Registration.Kind.typed.count })
        stage.press("Lock")
        XCTAssertTrue(stage.has("Locked")); XCTAssertFalse(service.registration.isOpen)
    }

    func testFailedUnlockOfTheRegistrationPageSaysSo() {
        approves = false
        let stage = Stage(RegistrationView(service: service))
        stage.press("Unlock…")
        XCTAssertTrue(stage.wait { stage.has("Not unlocked.") })
    }

    func testOpenRegistrationOpensWithoutAskingAgain() throws {
        _ = try service.registration.open()
        let asks = asked.count
        let stage = Stage(RegistrationView(service: service))
        XCTAssertTrue(stage.wait { stage.fields.count == Registration.Kind.typed.count })
        XCTAssertEqual(asked.count, asks)
        service.registration.close()
        XCTAssertTrue(stage.wait { stage.has("Locked") })
    }

    /// The hour is over while the page is open.
    func testRegistrationPageLocksItself() throws {
        hurry()
        var now: UInt64 = 1; service.unlock.now = { now }; _ = try service.registration.open()
        let stage = Stage(RegistrationView(service: service)); XCTAssertTrue(stage.wait { stage.fields.count == Registration.Kind.typed.count })
        now += 3_600_000_000_000; XCTAssertTrue(stage.wait { stage.has("Locked") }); XCTAssertEqual(Set(waited), [20])
    }
}
