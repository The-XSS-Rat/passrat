import ApplicationServices
import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRat
@testable import PassRatCore

/// A made-up page in a browser that doesn't exist, with password boxes that take what is put in them.
final class MadeUpPage {
    private var facts: [AXUIElement: [String: CFTypeRef]] = [:], last: pid_t = 900_000
    var takes = true
    /// What was filled in, in order.
    var filled: [String] = []
    private func make(_ facts: [String: Any], _ inside: [AXUIElement] = []) -> AXUIElement {
        last += 1; let element = AXUIElementCreateApplication(last)
        self.facts[element] = facts.mapValues { $0 as CFTypeRef }; self.facts[element]![kAXChildrenAttribute] = inside as CFArray
        return element
    }
    func box(mark: String = "") -> AXUIElement {
        var size = CGSize(width: 200, height: 30)
        return make([kAXRoleAttribute: kAXTextFieldRole, kAXSubroleAttribute: kAXSecureTextFieldSubrole, kAXSizeAttribute: AXValueCreate(.cgSize, &size)!, "AXDOMClassList": [mark]])
    }
    func page(_ site: String, _ inside: AXUIElement...) -> AXUIElement { make([kAXRoleAttribute: "AXWebArea", kAXURLAttribute: site], inside) }
    func show(pid: pid_t = 42, _ pages: AXUIElement...) { facts[AXUIElementCreateApplication(pid), default: [:]][kAXWindowsAttribute] = pages as CFArray }
    var filler: Filler {
        Filler(shellOrigins: [], screen: .init(value: { self.facts[$0]?[$1] }, set: { element, name, value in
            if name == kAXValueAttribute { guard self.takes else { return false }; self.filled.append(value as! String); self.facts[element]![name] = String(repeating: "•", count: (value as! String).utf16.count) as CFString }
            return true
        }, pause: { _ in }))
    }
}

/// What Claude, other agents and Chrome can ask for, and what they get back.
final class RequestTests: AppCase {
    private let page = MadeUpPage()
    private var site: String { "https://mail.example" }
    private var mail: Login { vault.list().first { $0.site == site }! }
    private func ask(_ action: String, chrome: Bool = false, _ change: (inout Request) -> Void = { _ in }) -> Reply {
        var request = Request(action: action); change(&request)
        return away { [service] in service!.handle(request, fromChrome: chrome) }
    }
    private func fill(_ browser: String? = nil, id: String? = nil) -> Reply { ask("fill") { $0.id = id ?? mail.id; $0.browser = browser } }
    private func canFill() { mayFill = true; browserPID = 42; Surroundings.filler = { [page] _ in page.filler } }

    // MARK: Filling

    func testFillsTheOpenPage() {
        canFill(); page.show(page.page(site, page.box()))
        let reply = fill(); XCTAssertTrue(reply.ok); XCTAssertEqual(reply.code, "filled"); XCTAssertEqual(page.filled, ["pw-1"]); XCTAssertFalse(reply.message.contains("pw-1"))
        XCTAssertEqual(service.log.all.last?.what, "Fill rat@example.com on \(mail.title)")
        // From Chrome's own key the approval holds for a day. What Claude asks for gets its own each time.
        for _ in 0..<2 { XCTAssertTrue(ask("fill", chrome: true) { $0.id = mail.id; $0.browser = "chrome"; $0.from = "Chrome"; $0.site = site }.ok) }
        XCTAssertEqual(asked.count, 1); XCTAssertTrue(asked[0].contains("fill the password for rat@example.com on \(site) in Google Chrome"))
    }

    func testSaysWhyNothingWasFilled() throws {
        XCTAssertEqual(fill().code, "notAllowed"); mayFill = true; XCTAssertEqual(fill().code, "noBrowser"); canFill()
        XCTAssertEqual(fill().code, "noPage"); page.show(page.page(site)); XCTAssertEqual(fill().code, "noField"); page.show(page.page(site, page.box(), page.box())); XCTAssertEqual(fill().code, "severalFields")
        page.show(page.page("https://other.example", page.page(site, page.box()))); XCTAssertEqual(fill().code, "embedded")
        page.show(page.page(site, page.box())); page.takes = false; XCTAssertEqual(fill().code, "refusedByPage"); XCTAssertEqual(page.filled, [])
        XCTAssertFalse(service.explain(.ready, mail, .claude).ok)
        XCTAssertEqual(fill("safari").message, "browser must be claude, chrome or xmode."); XCTAssertEqual(fill(id: "none").code, "notFound")
        XCTAssertEqual(ask("fill") { $0.id = mail.id; $0.site = "https://bank.example" }.code, "noPage", "that page may not get this login")
        service.filling.lock(); XCTAssertEqual(fill().code, "busy"); service.filling.unlock()
        try vault.save(site: "name:Home Wi-Fi", username: "", password: "x"); XCTAssertEqual(fill(id: vault.list().first { !$0.hasSite }!.id).code, "noPage")
        XCTAssertEqual(page.filled, []); XCTAssertTrue(service.log.all.allSatisfy { !$0.ok })
    }

    /// X mode shows one site, so it can't get the password of another one, even when it has that page open.
    func testXModeOnlyGetsItsOwnSite() {
        canFill(); page.show(page.page(site, page.box()))
        let refused = fill("xmode"); XCTAssertEqual(refused.code, "noPage"); XCTAssertTrue(refused.message.contains("its own page")); XCTAssertEqual(page.filled, []); XCTAssertEqual(asked, [])
        let real = Browser.siteOfXMode; defer { Browser.siteOfXMode = real }
        Browser.siteOfXMode = SHA256.hash(data: Data(site.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(fill("xmode").ok); XCTAssertEqual(page.filled, ["pw-1"])
        XCTAssertFalse(Browser.xmode.mayGet("\(site).evil.example")); XCTAssertTrue(Browser.chrome.mayGet("https://any.example"))
    }

    func testNotFilledWithoutApprovalOrAfterAChange() throws {
        canFill(); page.show(page.page(site, page.box())); page.takes = true
        approves = false; XCTAssertEqual(ask("fill", chrome: true) { $0.id = mail.id; $0.browser = "chrome"; $0.from = "Chrome" }.code, "notApproved")
        // Replaced while the person was approving.
        let id = mail.id, mine = try P256.KeyAgreement.PublicKey(x963Representation: sharing.me.publicKey)
        approves = true; Surroundings.approve = { [vault] _, _, done in try! vault!.change { next in
            var other = SealedLogin(id: id, site: next.logins[0].site, username: "other", savedOn: "Test Mac", savedAt: Date(), seals: [:]); other.seals[next.mac] = try Vault.seal("x", other, mine); next.logins[0] = other
        }; done(true) }
        XCTAssertEqual(ask("fill", chrome: true) { $0.id = mail.id; $0.browser = "chrome"; $0.from = "Chrome" }.code, "notFound")
        try vault.change { $0.logins[0].seals = [:] }; XCTAssertEqual(fill(id: id).code, "notReady"); XCTAssertEqual(page.filled, [])
    }

    func testTouchIDStaysOpenTooLong() throws {
        XCTAssertEqual(service.patience.fill, 120); XCTAssertEqual(service.patience.run, 60); XCTAssertEqual(service.unlock.patience, 120)
        let parts = AppDelegate.Parts().patience; XCTAssertEqual([parts.run, parts.passkey, parts.signUp], [120, 120, 600])
        canFill(); page.show(page.page(site, page.box())); service.patience = (0.05, 0.05); SoftKey.pause = 0.2
        service.bell = PhoneBell(hasPhones: { true }, ring: { _ in nil }); XCTAssertEqual(fill().code, "notApproved"); XCTAssertEqual(page.filled, []); try allow(); service.askToRun = { _ in .once }; let late = run(["ls"]); XCTAssertFalse(late.ok); XCTAssertTrue(late.message.contains("Touch ID was not given"), late.message)
        XCTAssertEqual(service.handleLogins(Request(action: "made up"), fromChrome: false).message, "Unknown request.")
    }

    func testLoginsForAPage() throws {
        var woken: [pid_t] = []; Surroundings.wake = { woken.append($0) }
        XCTAssertEqual(ask("match") { $0.site = "x y" }.code, "badSite")
        XCTAssertEqual(ask("match") { $0.site = "\(site)/login"; $0.passkey = PasskeyAsk(site: "mail.example", challenge: "AAAA") }.logins?.map(\.username), ["rat@example.com"]); XCTAssertEqual(woken, [])
        canFill(); let found = ask("match") { $0.site = site }; XCTAssertNil(found.passkeys); XCTAssertEqual(woken, [42]); XCTAssertEqual(ask("list").logins?.count, 2); XCTAssertEqual(woken, [42, 42, 42])
        for login in vault.list() { try vault.delete(id: login.id) }; XCTAssertEqual(ask("list").message, "The vault is empty.")
    }

    func testEntryBoxForClaude() {
        XCTAssertFalse(ask("add") { $0.site = "https://new.example" }.ok, "a box is open already")
        var shown: [String] = []; service.showEntryBox = { shown.append("\($0) \($1)"); return true }
        XCTAssertTrue(ask("add") { $0.site = "new.example"; $0.username = "rat" }.message.contains("https://new.example")); XCTAssertTrue(ask("add") { $0.name = "Home Wi-Fi" }.message.contains("for Home Wi-Fi."))
        XCTAssertFalse(ask("add") { $0.name = " " }.ok); XCTAssertFalse(ask("add") { $0.site = "x y" }.ok); XCTAssertEqual(shown, ["https://new.example rat", "name:Home Wi-Fi "])
    }

    // MARK: Projects

    private func allow() throws { try service.book.setGrant(agent: Agent.claude, project: project.id, environments: ["dev"]) }
    private func run(_ words: [String], _ names: [String] = ["API_KEY"], folder: String? = nil) -> Reply { ask("run") { $0.project = "Backend"; $0.environment = "dev"; $0.names = names; $0.command = words; $0.folder = folder ?? dir.path; $0.path = "/usr/bin:/bin" } }

    func testAsksForAProject() throws {
        var access: [AccessAsk] = []; service.showAccess = { access.append($0) }
        XCTAssertTrue(ask("access") { $0.project = "Shop\n"; $0.environment = "dev"; $0.reason = "Because" }.ok); wait { !access.isEmpty }
        XCTAssertEqual(access, [AccessAsk(agentID: Agent.claude, agent: "Claude", project: "Shop", environment: "dev", reason: "Because")]); XCTAssertEqual(ask("made up").message, "Unknown request.")
        XCTAssertFalse(ask("secrets").ok); try allow()
        XCTAssertFalse(ask("secret") { $0.project = "backend"; $0.environment = "dev"; $0.name = "1" }.ok); XCTAssertFalse(ask("secret") { $0.project = "backend"; $0.environment = "dev"; $0.name = "NEW" }.ok)
        var shown: [String] = []; service.showSecretBox = { shown.append("\($0.name) \($1) \($2) \($3)"); return true }
        XCTAssertTrue(ask("secret") { $0.project = "backend"; $0.environment = "dev"; $0.name = "NEW" }.ok); XCTAssertEqual(shown, ["Backend dev NEW Claude"])
        // A project of another device can be used, but nothing can be added to it here.
        let theirs = Project(id: UUID().uuidString.lowercased(), name: "Theirs", environments: ["dev"], changedAt: Date(), changedOn: "x"); XCTAssertTrue(try vault.receive(Vault.Shared(logins: [], retired: [], projects: [theirs], secrets: [], kind: "member", format: 1, at: Date()), as: "device"))
        try service.book.setGrant(agent: Agent.claude, project: theirs.id, environments: ["dev"]); XCTAssertTrue(ask("secret") { $0.project = "Theirs"; $0.environment = "dev"; $0.name = "NEW" }.message.contains("Another device shares Theirs"))
    }

    func testCommandsThatDoNotRun() throws {
        try allow(); service.askToRun = { _ in .once }
        XCTAssertFalse(run([]).ok); XCTAssertFalse(run(["ls"], folder: "x").ok); XCTAssertTrue(run(["ls"], ["PATH"]).message.contains("PATH can't be set"))
        service.asking.lock(); XCTAssertEqual(run(["ls"]).message, "Another command is waiting for approval."); service.asking.unlock()
        // Not a program, although it has the name of one.
        let file = dir.appendingPathComponent("broken"); try Data([0xca, 0xfe, 0xba, 0xbe]).write(to: file); try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        XCTAssertEqual(run([file.path]).message, "The command could not be started."); XCTAssertEqual(service.log.all.last?.ok, false)
        service.askToRun = { _ in .tooLate }; XCTAssertTrue(run(["ls"]).message.contains("within two minutes"))
        let secret = vault.contents.secrets.first { $0.name == "API_KEY" }!
        // Touch ID doesn't open what can't be opened.
        service.askToRun = { _ in .once }; try vault.change { next in let at = next.secrets.firstIndex { $0.id == secret.id }!; next.secrets[at].seals[next.mac] = Seal(encapsulatedKey: Data(), ciphertext: Data()) }
        XCTAssertTrue(run(["ls"]).message.contains("Nothing ran"))
        try vault.change { next in next.secrets[next.secrets.firstIndex { $0.id == secret.id }!].seals = [:] }; XCTAssertTrue(run(["ls"]).message.contains("two values or waits for another Mac"))
    }

    func testAllowedForAnHour() throws {
        let command = try Command(["ls"], folder: dir.path, path: "/bin"), key = Allowances.Key(agent: "a", project: "p", environment: "dev", secrets: ["s"], command: command), all = Allowances(); var changes = 0; all.changed = { changes += 1 }
        all.keep(key, ["A": "x"], for: 0.1); XCTAssertEqual(all.values(key), ["A": "x"]); XCTAssertEqual(all.all.map(\.id), [key])
        let other = Allowances.Key(agent: "b", project: "p", environment: "dev", secrets: ["s"], command: command); all.keep(other, ["A": "y"]); XCTAssertEqual(all.all.map(\.key.agent), ["a", "b"], "what ends first comes first")
        wait { changes == 3 }; XCTAssertNil(all.values(key)); XCTAssertEqual(all.all.map(\.key), [other])
    }

    func testApprovalThatNobodyGives() {
        // Touch ID that stays open until PassRat gives up.
        var answer: ((Bool) -> Void)?; Surroundings.approve = { context, _, done in answer = done; DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done(false) } }
        let unlock = Unlock(); unlock.patience = 0.1
        XCTAssertEqual(away { do { try unlock.with("test") { _ in XCTFail("not approved") }; return "" } catch { return error.localizedDescription } }, PassRatError.notApproved.localizedDescription); XCTAssertNotNil(answer); XCTAssertFalse(unlock.isOpen)
    }

    // MARK: Questions

    func testMessageThatRingsLater() {
        // Someone is using the Mac, so the phone isn't alerted yet.
        let bell = PhoneBell(hasPhones: { true }, ring: { _ in nil }); var idle = 0.0; let lock = NSLock(), start = Date(); bell.idle = { lock.withLock { idle } }; bell.pause = { usleep(1000) }; bell.now = { start.addingTimeInterval(Date().timeIntervalSince(start) * 500) }
        service.bell = bell
        let reply = ask("notify") { $0.name = "Look at this"; $0.reason = "Release" }
        XCTAssertTrue(reply.ok); XCTAssertTrue(reply.message.contains("wasn't alerted yet")); lock.withLock { idle = 1000 }; service.questions.all.forEach { _ = service.questions.withdraw($0.id) }
    }

    private func question(_ text: String, _ options: [String] = ["Red", "Blue"]) { _ = ask(options.isEmpty ? "notify" : "ask") { $0.name = text; $0.names = options; $0.reason = "Paint"; $0.site = "https://claude.ai/chat/made-up" } }

    func testQuestionsOnTheScreen() throws {
        let desk = QuestionDesk(service.questions); var counts: [Int] = []; desk.changed = { counts.append($0.count) }; service.questions.changed = { DispatchQueue.main.async { desk.reload() } }
        desk.show(); XCTAssertEqual(windows.count, 0, "nothing to show"); XCTAssertFalse(desk.inUse)
        question("Which colour?"); wait { self.windows.count == 1 }; XCTAssertEqual(did, ["ping"]); XCTAssertEqual(counts, [1])
        let panel = try XCTUnwrap(windows[0] as? QuestionPanel), stage = Stage(panel); XCTAssertEqual(panel.sharingType, .none, "not in screenshots"); XCTAssertTrue(panel.canBecomeKey); XCTAssertTrue(panel.contentView!.acceptsFirstMouse(for: nil)); XCTAssertTrue(stage.has("Which colour?"))
        // A program can press a button, but that isn't an answer.
        stage.press("Red"); XCTAssertTrue(stage.has("only takes a click or key press made on this Mac itself")); XCTAssertEqual(service.questions.all.count, 1)
        var now = Date().addingTimeInterval(5); desk.input.now = { now }
        func click() { desk.input.pressed(byProcess: 0) }
        stage.press("Open Thread"); XCTAssertEqual(opened.map(\.absoluteString), ["https://claude.ai/chat/made-up"])
        stage.press("Later"); XCTAssertFalse(panel.isVisible); desk.show(asked: true); XCTAssertTrue(panel.isVisible)
        question("And the door?"); wait { counts.last == 2 }; XCTAssertTrue(stage.has("1 of 2")); XCTAssertEqual(did, ["ping"], "it doesn't ring again so soon")
        desk.reload(); now = now.addingTimeInterval(5); click(); stage.press("Blue"); wait { counts.last == 1 }; XCTAssertTrue(stage.has("And the door?"))
        now = now.addingTimeInterval(5); stage.type("  Green ", in: 0); click(); stage.press("Send"); wait { counts.last == 0 }; XCTAssertFalse(panel.isVisible)
        question("Third?"); wait { counts.last == 1 }; now = now.addingTimeInterval(5); click(); stage.press("Don't Answer"); wait { counts.last == 0 }
        question("Read this", []); wait { counts.last == 1 }; now = now.addingTimeInterval(5); click(); stage.press("OK"); wait { counts.last == 0 }
        withExtendedLifetime(desk) {}
    }

    func testClicksOfPrograms() throws {
        let input = RealInput(), panel = QuestionPanel(EmptyPanel(), input: input); panel.alphaValue = 0
        func event(_ type: CGEventType, from pid: Int64) throws -> NSEvent {
            let event = try XCTUnwrap(type == .keyDown ? CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) : CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: -5000, y: -5000), mouseButton: .left))
            event.setIntegerValueField(.eventSourceUnixProcessID, value: pid); return try XCTUnwrap(NSEvent(cgEvent: event))
        }
        panel.sendEvent(try event(.leftMouseDown, from: 0)); XCTAssertTrue(input.use(), "a real click"); XCTAssertFalse(input.use(), "gives one answer")
        panel.sendEvent(try event(.leftMouseDown, from: 77)); XCTAssertFalse(input.use(), "made by a program")
        panel.sendEvent(try event(.leftMouseDown, from: 0)); panel.sendEvent(try event(.leftMouseUp, from: 77)); XCTAssertFalse(input.use(), "let go by a program")
        panel.sendEvent(try event(.keyDown, from: 0)); XCTAssertTrue(input.use()); panel.sendEvent(try event(.mouseMoved, from: 0)); XCTAssertFalse(input.use())
    }
}
import SwiftUI
private struct EmptyPanel: View { var body: some View { Text("made up").frame(width: 100, height: 100) } }
