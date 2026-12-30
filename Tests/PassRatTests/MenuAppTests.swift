import AppKit
import CryptoKit
import XCTest
@testable import PassRat
@testable import PassRatCore

/// PassRat as a whole: starting up, its menu and the windows it opens. With a made-up vault, home folder and Applications folder.
final class MenuAppTests: AppCase {
    private struct Silent: PushLine { func send(_ request: URLRequest) -> Int? { 201 } }
    private struct NoToken: TokenPlace { func load() -> String? { nil }; func save(_ token: String) {}; func delete() {} }
    private var home: URL { dir.appendingPathComponent("home") }
    private let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    private var app: URL { home.appendingPathComponent("Applications/PassRat.app") }
    private var parts: AppDelegate.Parts!
    private var delegate: AppDelegate!
    private var updater: Updater?
    private var mainMenu: NSMenu?

    override func setUpWithError() throws {
        try super.setUpWithError()
        mainMenu = NSApplication.shared.mainMenu
        try copy(at: app)
        parts = AppDelegate.Parts()
        parts.folder = dir; parts.app = app
        var installer = Installer(app: app, home: home); installer.programs = []; installer.shared = dir.appendingPathComponent("Applications"); parts.installer = installer
        parts.vault = { [vault] _ in vault! }; parts.sharing = { [sharing] _, _ in sharing! }
        parts.member = { vault, folder in Member(directory: folder, vault: vault, syncKey: P256.KeyAgreement.PrivateKey(), tokens: NoToken(), files: false) { WorkerLine(base: URL(string: "https://\($0)")!, agent: "test") } }
        parts.phones = { try Phones(directory: $0, line: Silent()) }
        parts.github = .init(load: { nil }, save: { _ in }, delete: {}, send: { _ in throw GitHubProblem.noToken }, approve: { withApproval($0, $1, done: $2) })
        parts.updater = { [unowned self] app in
            var requirement: SecRequirement?; SecRequirementCreateWithString("identifier \"example.passrat\"" as CFString, [], &requirement)
            updater = Updater(app: app, finder: UpdateFinder(key: P256.Signing.PrivateKey().publicKey, build: 1), requirement: requirement!); return updater
        }
        Surroundings.settings.set(version, forKey: "setUp") // the setup page was shown for this version
    }
    override func tearDown() {
        windows.forEach { $0.close() }
        NSApp.mainMenu = mainMenu; delegate = nil
        super.tearDown()
    }

    private func copy(at app: URL) throws {
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources/extension"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: app.appendingPathComponent("Contents/Resources/extension/manifest.json"))
        XCTAssertTrue(NSDictionary(dictionary: ["CFBundleIdentifier": Installer.bundleID]).write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true))
    }
    private func start() { delegate = AppDelegate(parts); delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification)) }
    /// A phone that gets alerts, so waiting windows are watched.
    private func addPhone() throws {
        let phone: [String: Any] = ["id": "p1", "name": "My iPhone", "added": 0, "endpoint": "https://web.push.apple.com/x", "host": "passrat.example.workers.dev",
                                    "publicKey": P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString(), "auth": Data(count: 16).base64EncodedString(), "key": Data(count: 32).base64EncodedString()]
        try JSONSerialization.data(withJSONObject: ["sender": P256.Signing.PrivateKey().rawRepresentation.base64EncodedString(), "phones": [phone]]).write(to: dir.appendingPathComponent("phones.json"))
    }
    private func shown(_ name: String) -> NSWindow? { windows.last { $0.identifier?.rawValue == name && $0.contentViewController != nil } }
    private func stage(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> Stage { wait(file: file, line: line) { shown(name) != nil }; return Stage(try XCTUnwrap(shown(name), file: file, line: line)) }
    private func entry(_ title: String) throws -> NSMenuItem { try XCTUnwrap(statusItem.menu?.items.first { $0.title.hasPrefix(title) }, title) }
    private func choose(_ title: String) throws { let item = try entry(title); XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item)) }
    private func send(_ action: String, _ change: (inout Request) -> Void = { _ in }) -> Reply? { var request = Request(action: action); change(&request); return away { [request] in Socket.ask(request) } }
    /// Asks, and lets the test answer in the window meanwhile.
    private func send(_ action: String, _ change: (inout Request) -> Void, during: () throws -> Void) throws -> Reply {
        var request = Request(action: action), reply: Reply??; change(&request)
        DispatchQueue.global().async { [request] in let got = Socket.ask(request); DispatchQueue.main.async { reply = .some(got) } }
        try during(); wait { reply != nil }
        return try XCTUnwrap(reply!)
    }

    // MARK: Starting

    func testStartsAndShowsItsMenu() throws {
        Surroundings.settings.set("old", forKey: "setUp"); start()
        XCTAssertEqual(alerts, []); XCTAssertEqual(Surroundings.settings.string(forKey: "setUp"), version)
        XCTAssertNotNil(shown("main"), "the setup page, once for each version"); XCTAssertTrue(did.contains("dock"))
        XCTAssertEqual(NSApp.mainMenu?.items.compactMap(\.submenu?.title), ["PassRat", "Edit", "Window"])
        wait { FileManager.default.fileExists(atPath: self.home.appendingPathComponent("Applications/PassRat Chrome Extension/manifest.json").path) }
        let menu = try XCTUnwrap(statusItem.menu); delegate.menuNeedsUpdate(menu)
        XCTAssertTrue(try entry("Lock Now").isHidden); XCTAssertTrue(try entry("Fill In 0").isHidden); XCTAssertTrue(try entry("Version").title.hasPrefix("Version"))
        for (title, section) in [("Open PassRat…", nil), ("Registration Information…", Section.registration), ("Import…", .importing), ("Setup…", .setup), ("Fill In", .github)] as [(String, Section?)] {
            try choose(title); if section == .registration { XCTAssertEqual(shown("main")?.sharingType, NSWindow.SharingType.none, "not in screenshots") } else { XCTAssertEqual(shown("main")?.sharingType, .readOnly) }
        }
        XCTAssertEqual(windows.filter { $0.identifier?.rawValue == "main" }.count, 1); XCTAssertTrue(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        did = []; shown("main")?.close(); XCTAssertEqual(did, ["no dock"])
        try choose("Add Login…"); XCTAssertTrue(try stage("entry").has("Add a login") || shown("entry")?.title == "Add a login"); XCTAssertEqual(shown("entry")?.sharingType, NSWindow.SharingType.none)
        delegate.windowWillClose(Notification(name: NSWindow.willCloseNotification)) // not about a window
    }

    func testLockAndEmptySecretsInTheMenu() throws {
        start(); let menu = try XCTUnwrap(statusItem.menu)
        try vault.addWanted(["NEW"], project: project.id, environment: "dev", source: "GitHub")
        delegate.menuNeedsUpdate(menu); XCTAssertFalse(try entry("Fill In 1 Empty Secret…").isHidden)
        try choose("Lock Now")
    }

    func testOpensAgainAfterAnUpdate() throws {
        Surroundings.settings.set(true, forKey: "reopen"); Surroundings.settings.set(true, forKey: "couldFill"); mayFill = true; start()
        XCTAssertNotNil(shown("main")); XCTAssertFalse(did.contains("activate"), "without getting in the way"); XCTAssertNil(Surroundings.settings.object(forKey: "reopen")); XCTAssertNil(Surroundings.settings.object(forKey: "couldFill"))
        // What the updater asks and tells.
        let updater = try XCTUnwrap(updater); XCTAssertFalse(updater.isBusy()); XCTAssertEqual(updater.folders(), []); cloudDrive = dir.appendingPathComponent("cloud"); XCTAssertEqual(updater.folders().map(\.lastPathComponent), ["PassRat"])
        delegate.model.section = .projects; updater.leaving(); XCTAssertEqual(Surroundings.settings.string(forKey: "reopen"), "Projects")
        updater.tell("Not installed", "Made-up reason"); XCTAssertTrue(try stage("update").has("Made-up reason")); XCTAssertTrue(updater.isBusy()); shown("update")?.close(); XCTAssertFalse(updater.isBusy())
    }

    func testAnUpdateWaitsWhileTheMainWindowIsUsed() throws {
        Surroundings.settings.set("Projects", forKey: "reopen"); Surroundings.settings.set(true, forKey: "reopenInFront"); start()
        XCTAssertEqual(delegate.model.section, .projects); XCTAssertTrue(did.contains("activate"), "it was in front before"); XCTAssertNil(Surroundings.settings.object(forKey: "reopenInFront"))
        let updater = try XCTUnwrap(updater), main = try XCTUnwrap(shown("main")); XCTAssertFalse(updater.isBusy(), "an open window alone doesn't hold it back")
        func click(_ window: Int) throws -> NSEvent { try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)) }
        delegate.saw(try click(0)); XCTAssertFalse(updater.isBusy(), "a click somewhere else")
        delegate.model.hasUnsaved = true; XCTAssertTrue(updater.isBusy()); delegate.model.hasUnsaved = false; XCTAssertFalse(updater.isBusy())
        Unlock.working.start(); XCTAssertTrue(updater.isBusy()); Unlock.working.stop(); XCTAssertFalse(updater.isBusy())
        NSApp.sendEvent(try click(main.windowNumber)); XCTAssertTrue(updater.isBusy(), "someone just clicked in it")
    }

    func testAsksForPageFillingAgainWhenItWasLost() { Surroundings.settings.set(true, forKey: "couldFill"); start(); XCTAssertNotNil(shown("main")) }

    func testWorksWithoutPhones() throws { parts.phones = { _ in throw PhoneProblem.badAnswer }; start(); XCTAssertEqual(alerts, []); delegate.model.newPhone(); XCTAssertNil(shown("phone")); XCTAssertEqual(send("list")?.logins?.count, 2) }

    func testCanNotStart() throws {
        parts.vault = { _ in throw PassRatError.notApproved }; start(); XCTAssertEqual(alerts, ["PassRat can't start"]); XCTAssertEqual(did.last, "exit 1")
        // Another one has the socket.
        alerts = []; parts.vault = { [vault] _ in vault! }; XCTAssertTrue(Socket.serve { _, _ in Reply(ok: true, message: "") }); start(); XCTAssertEqual(alerts, ["PassRat can't start"]); XCTAssertNil(statusItem)
        alerts = []; parts.installer = Installer(app: dir.appendingPathComponent("Downloads/PassRat.app"), home: home); start(); XCTAssertEqual(alerts, ["Move PassRat first"])
    }

    func testOlderCopies() throws {
        let old = dir.appendingPathComponent("Applications/PassRat.app"); try copy(at: old); var quit = 0, gone = false
        copies = [.init(place: app, quit: { XCTFail("that is this one") }, isGone: { false }), .init(place: old, quit: { quit += 1; DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { gone = true } }, isGone: { gone })]
        start(); XCTAssertEqual(quit, 1); XCTAssertTrue(gone); XCTAssertTrue(did.contains("trash PassRat.app")); XCTAssertEqual(alerts, [])
        copies = [.init(place: nil, quit: {}, isGone: { false })]; did = []; start(); XCTAssertEqual(alerts, ["PassRat can't start"]); XCTAssertEqual(did, ["activate", "exit 1"], "nothing goes in the Trash while it runs")
    }

    func testLockedFiles() throws {
        let settings = home.appendingPathComponent(".claude.json"); try Data("{}".utf8).write(to: settings)
        // Everything belongs to someone else in the eyes of this installer.
        var installer = Installer(app: dir.appendingPathComponent("Applications/PassRat.app"), home: home, owner: getuid() + 1); installer.shared = dir.appendingPathComponent("Applications"); installer.programs = []; parts.installer = installer
        confirms = false; start(); XCTAssertEqual(alerts, ["Some PassRat files are locked"]); XCTAssertEqual(did, ["activate", "exit 0"]); XCTAssertEqual(commands, [])
        confirms = true; alerts = []; start(); XCTAssertEqual(alerts, ["Some PassRat files are locked", "PassRat can't start"]); XCTAssertTrue(commands[0].contains("/usr/sbin/chown")); XCTAssertNil(statusItem)
        alerts = []; Surroundings.asAdministrator = { [home] _ in try? FileManager.default.removeItem(at: home) }; start(); XCTAssertEqual(alerts, ["Some PassRat files are locked"]); XCTAssertNotNil(statusItem)
    }

    // MARK: What agents ask for

    func testBoxesForAgents() throws {
        try addPhone(); try AgentBook(directory: dir).setGrant(agent: Agent.claude, project: project.id, environments: ["dev"]); start()
        XCTAssertEqual(send("add") { $0.site = "https://new.example"; $0.username = "rat" }?.ok, true); XCTAssertNotNil(shown("entry")); XCTAssertEqual(send("add") { $0.name = "Wi-Fi" }?.ok, false, "one is open already")
        XCTAssertEqual(send("secret") { $0.project = "Backend"; $0.environment = "dev"; $0.name = "NEW" }?.ok, false); shown("entry")?.close()
        XCTAssertEqual(send("add") { $0.name = "Wi-Fi" }?.ok, true); shown("entry")?.close()
        XCTAssertEqual(send("secret") { $0.project = "Backend"; $0.environment = "dev"; $0.name = "NEW" }?.ok, true); XCTAssertEqual(shown("entry")?.title, "Claude asks for a secret"); shown("entry")?.close()
        let file = dir.appendingPathComponent("made-up.env"); try Data("KEY=made-up-long-value\n".utf8).write(to: file)
        let ask: (inout Request) -> Void = { $0.project = "Backend"; $0.environment = "dev"; $0.pointers = [Pointer(name: "KEY", file: file.path, key: "KEY", after: nil)]; $0.folder = "/" }
        XCTAssertEqual(send("import", ask)?.ok, true); XCTAssertNotNil(shown("import")); XCTAssertEqual(send("import", ask)?.ok, false); shown("import")?.close()
        // Two requests at once: the person keeps reading the first one.
        for name in ["First", "Second"] { XCTAssertEqual(send("access") { $0.project = name; $0.environment = "dev"; $0.reason = "r" }?.ok, true) }
        let main = try stage("main"); XCTAssertTrue(main.wait { main.has("First") }); XCTAssertFalse(main.has("Second"))
        for name in ["Site", "Other"] { XCTAssertEqual(send("link") { $0.claude = "chan_01madeupmadeupmadeup"; $0.name = name }?.ok, true) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    func testCommandNeedsTheWindow() throws {
        try addPhone(); try AgentBook(directory: dir).setGrant(agent: Agent.claude, project: project.id, environments: ["dev"]); start()
        let ask: (inout Request) -> Void = { [dir] in $0.project = "Backend"; $0.environment = "dev"; $0.names = ["API_KEY"]; $0.command = ["/bin/echo", "made up"]; $0.folder = dir!.path; $0.path = "/bin" }
        let ran = try send("run", ask) { try stage("run").press("Allow Once…") }; XCTAssertTrue(ran.ok, ran.message); XCTAssertNil(shown("run"))
        let denied = try send("run", ask) { wait { self.shown("run") != nil }; shown("run")?.close() }; XCTAssertFalse(denied.ok, "closing the window is a no")
        let hour = try send("run", ask) { try stage("run").press("Allow for 1 Hour…") }; XCTAssertTrue(hour.ok); XCTAssertEqual(send("run", ask)?.ok, true, "without asking again")
        // Something else in the vault changes: that hour goes on.
        try vault.save(site: "name:Other", username: "", password: "x"); RunLoop.main.run(until: Date().addingTimeInterval(0.1)); XCTAssertEqual(send("run", ask)?.ok, true)
        // The Mac locks: the hour is over.
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil); parts.patience.run = 0.2
        XCTAssertFalse(try send("run", ask) { try stage("run").press("Deny") }.ok)
        delegate.menuNeedsUpdate(try XCTUnwrap(statusItem.menu)); try choose("Lock Now")
    }

    func testNobodyAnswers() throws {
        try AgentBook(directory: dir).setGrant(agent: Agent.claude, project: project.id, environments: ["dev"]); askedByChrome = true; parts.patience = (0.3, 0.3, 0.3); start()
        XCTAssertTrue(try XCTUnwrap(send("run") { $0.project = "Backend"; $0.environment = "dev"; $0.names = ["API_KEY"]; $0.command = ["/bin/ls"]; $0.folder = dir.path; $0.path = "/bin" }).message.contains("within two minutes"))
        XCTAssertEqual(send("passkeyCreate", passkey)?.code, "cancelled"); XCTAssertEqual(send("register", form)?.code, "cancelled"); XCTAssertNil(shown("signup")); XCTAssertNil(shown("passkey")); XCTAssertEqual(did.filter { $0 == "hide" }.count, 2, "back to the page")
    }

    private let passkey: (inout Request) -> Void = { $0.site = "https://login.example.com"; $0.from = "Chrome"; $0.passkey = PasskeyAsk(site: "example.com", challenge: "AAAA", account: "cmF0", username: "rat") }
    private let form: (inout Request) -> Void = { $0.site = "https://new.example"; $0.from = "Chrome"; $0.fields = ["email"] }

    func testPasskeysAndForms() throws {
        askedByChrome = true; var info = Registration(); info[.email] = "rat@example.com"; try vault.saveRegistration(info); start()
        XCTAssertEqual(try send("passkeyCreate", passkey) { try stage("passkey").press("Another Way") }.code, "another")
        XCTAssertTrue(try send("passkeyCreate", passkey) { try stage("passkey").press("Save…") }.ok); XCTAssertEqual(vault.passkeys.count, 1)
        XCTAssertEqual(try send("passkeyCreate", passkey) { wait { self.shown("passkey") != nil }; shown("passkey")?.close() }.code, "cancelled")
        XCTAssertEqual(try send("register", form) { try stage("signup").press("Cancel") }.code, "cancelled")
        XCTAssertEqual(try send("register", form) { wait { self.shown("signup") != nil }; shown("signup")?.close() }.code, "cancelled")
        // Asked again: the first window makes place.
        var first: Reply?; var again = Request(action: "register"); form(&again); DispatchQueue.global().async { let got = Socket.ask(again); DispatchQueue.main.async { first = got } }
        wait { self.shown("signup") != nil }; let one = shown("signup")
        XCTAssertEqual(try send("register", form) { wait { self.shown("signup") != nil && self.shown("signup") !== one }; try stage("signup").press("Cancel") }.code, "cancelled"); wait { first != nil }; XCTAssertEqual(first?.code, "cancelled")
    }

    /// Any program can say it is Chrome. What counts is which process asks.
    func testOnlyTheRealChromeCountsAsChrome() throws {
        let page = MadeUpPage(), mail = try XCTUnwrap(vault.list().first { $0.site == "https://mail.example" }); mayFill = true; browserPID = 42; page.show(page.page("https://mail.example", page.box())); Surroundings.filler = { _ in page.filler }
        var pids: [pid_t] = [], real = false; let lock = NSLock(); Surroundings.isChrome = { pid in lock.withLock { pids.append(pid); return real } }; start()
        XCTAssertEqual(send("passkeyCreate", passkey)?.code, "none"); XCTAssertEqual(send("register", form)?.code, "none"); XCTAssertNil(shown("passkey")); XCTAssertNil(shown("signup"))
        XCTAssertEqual(pids, [getpid(), getpid()], "the process that asks is looked at")
        let fill: (inout Request) -> Void = { $0.id = mail.id; $0.browser = "chrome"; $0.from = "Chrome"; $0.site = mail.site }
        _ = send("fill", fill); XCTAssertEqual(asked, [], "it doesn't get the approval that lasts 24 hours"); XCTAssertFalse(delegate.model.service.unlock.isOpen)
        real = true; _ = send("fill", fill); XCTAssertEqual(asked.count, 1); XCTAssertTrue(delegate.model.service.unlock.isOpen)
    }

    func testDetailsCanBeChangedFromTheForm() throws {
        askedByChrome = true; start()
        XCTAssertEqual(try send("register", form) { let form = try stage("signup"); form.press("Unlock…"); XCTAssertTrue(form.wait { form.has("There is no registration information yet.") }); form.press("Fill It In…"); wait { self.delegate.model.section == .registration }; try stage("signup").press("Cancel") }.code, "cancelled")
    }

    func testNothingHappensOnceItIsGone() throws {
        cloudDrive = dir.appendingPathComponent("cloud"); start(); let model = try XCTUnwrap(delegate.model), sharing = try XCTUnwrap(delegate.sharing), desk = try XCTUnwrap(delegate.desk), updater = try XCTUnwrap(updater), changed = try XCTUnwrap(vault.changed)
        weak var gone = delegate; delegate = nil; XCTAssertNil(gone); let before = windows.count
        model.addCodes(); model.sendOnce(.typed); model.newSerial(); model.newPhone(); model.reveal("a", "b"); model.addLogin(); model.addSecret("", "", ""); changed(); desk.changed?([]); sharing.wantsAttention?(.people)
        updater.tell("a", "b"); updater.leaving(); XCTAssertTrue(updater.isBusy()); XCTAssertEqual(windows.count, before)
    }

    func testAnswersCountOnce() throws {
        askedByChrome = true; start()
        for (action, name, button, make) in [("passkeyCreate", "passkey", "Another Way", passkey), ("register", "signup", "Cancel", form)] {
            _ = try send(action, make) { let stage = try stage(name), button = try XCTUnwrap(stage.buttons.first { $0.words.contains(button) }); button.press(); button.press() }
        }
    }

    func testFillingFromTheSetupPage() throws { mayFill = false; start(); try choose("Setup…"); let main = try stage("main"); mayFill = true; main.press("Allow…"); XCTAssertNotNil(shown("filling")) }

    /// The program itself, as Claude and Chrome start it. It gets nothing that reaches a PassRat.
    func testTheProgramItself() throws {
        let program = Bundle(for: MenuAppTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("PassRat"), base = Socket.folder
        func run(_ words: [String], _ said: String) throws -> (Int32, String) {
            let process = Process(), input = Pipe(), output = Pipe(); process.executableURL = program; process.arguments = words; process.standardInput = input
            // Its own home folder, so it only ever finds the PassRat of this test.
            process.environment = ProcessInfo.processInfo.environment.merging(["CFFIXED_USER_HOME": base.path]) { $1 }; process.standardOutput = output
            try process.run(); input.fileHandleForWriting.write(Data(said.utf8)); try input.fileHandleForWriting.close(); let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); process.waitUntilExit()
            return (process.terminationStatus, text)
        }
        let ping = try run(["mcp"], "{\"id\":1,\"method\":\"ping\"}\n"); XCTAssertEqual(ping.0, 0); XCTAssertTrue(ping.1.contains("\"id\":1"))
        for caller in [ChromeHost.extensionOrigin, "chrome-extension://other/"] { let answer = try run([caller], ""); XCTAssertEqual(answer.0, 0); XCTAssertEqual(answer.1, "") }
        Socket.folder = base.appendingPathComponent("Library/Application Support/PassRat"); defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: Socket.folder, withIntermediateDirectories: true); var waits: [String] = []; let lock = NSLock()
        XCTAssertTrue(Socket.serve { request, _ in lock.withLock { waits.append("\(request.action) \(request.id ?? "")") }; return Reply(ok: true, message: "Blue", code: "answered") })
        let blue = try run(["wait", "made-up"], ""); XCTAssertEqual(blue.0, 0); XCTAssertEqual(blue.1, "Blue\n"); XCTAssertEqual(lock.withLock { waits }, ["answer made-up"])
    }

    func testLockNow() throws {
        browserPID = 42; mayFill = true; start(); let menu = try XCTUnwrap(statusItem.menu), id = try XCTUnwrap(vault.list().first { $0.site == "https://mail.example" }?.id)
        // Something approved in the window opens the vault for the day.
        delegate.model.copy("made up") { [vault] in try vault!.openPassword(id: id, context: $0).password }; wait { self.asked.count == 1 && Surroundings.board.string(forType: .string) == "pw-1" }
        delegate.menuNeedsUpdate(menu); XCTAssertTrue(try entry("Lock Now").title.contains("open until")); XCTAssertFalse(try entry("Lock Now").isHidden)
        try choose("Lock Now"); delegate.menuNeedsUpdate(menu); XCTAssertTrue(try entry("Lock Now").isHidden)
    }

    func testQuestionsReachThePhones() throws {
        try moveToCloud(); try addPhone(); start()
        XCTAssertEqual(send("ask") { $0.name = "Which colour?"; $0.names = ["Red", "Blue"]; $0.reason = "Paint" }?.ok, true)
        // The answer to a message only comes once the phone was alerted or someone is at the Mac.
        DispatchQueue.global().async { _ = Socket.ask(Request(action: "notify", name: "Look", reason: "Paint")) }
        wait { self.bucket.files.keys.contains { $0.hasPrefix("ask-") } }
        let phones = try XCTUnwrap(delegate.sharing.phones); phones.remove(try XCTUnwrap(phones.all.first)); wait { phones.all.isEmpty }
        try choose("Open PassRat…"); delegate.model.addCodes(); XCTAssertNotNil(shown("codes")); XCTAssertEqual(shown("codes")?.sharingType, NSWindow.SharingType.none); shown("codes")?.close()
    }

    /// What PassRat really asks this Mac, as far as that shows and changes nothing.
    func testTheRealSurroundings() throws {
        let real = Self.real; XCTAssertEqual(real.cloudDrive().map { $0.lastPathComponent == "com~apple~CloudDocs" } ?? true, true); XCTAssertFalse(real.isChrome(getpid())); _ = real.mayFill(); _ = real.copies(); _ = real.camera(); _ = real.editor(); XCTAssertEqual(real.pause(3), 3)
        var may: Bool?? = nil; Task { may = .some(await real.mayUseCamera()) }; wait { may != nil }; XCTAssertEqual(may, .some(nil), "tests have no camera")
        for browser in Browser.allCases { _ = real.pid(browser); XCTAssertEqual(real.filler(browser).shellOrigins, browser.filler.shellOrigins) }
        real.wake(999_999); real.trash(dir.appendingPathComponent("nothing")); XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 10, height: 10), styleMask: .borderless, backing: .buffered, defer: false); window.isReleasedWhenClosed = false; window.alphaValue = 0
        real.appear(window, false); XCTAssertTrue(window.isVisible); window.orderOut(nil); real.appear(window, true); XCTAssertTrue(window.isVisible); window.orderOut(nil); real.float(window); XCTAssertTrue(window.isVisible); window.close()
    }

    // MARK: Windows of the main window

    func testWindowsFromTheMainWindow() throws {
        try addPhone(); start(); try choose("Open PassRat…")
        let model = try XCTUnwrap(delegate.model)
        model.sendOnce(.typed); XCTAssertEqual(model.section, .links, "it needs a Worker first"); XCTAssertNil(shown("link"))
        model.addLogin(); shown("entry")?.close(); model.addSecret(project.id, "dev", ""); XCTAssertEqual(shown("entry")?.title, "Add a secret"); shown("entry")?.close()
        model.newSerial(); XCTAssertNotNil(shown("serial")); shown("serial")?.close(); model.newPhone(); XCTAssertNotNil(shown("phone")); shown("phone")?.close()
        for value in ["one", "two"] { model.reveal("Title", value); XCTAssertTrue(try stage("value").has(value)) }; try stage("value").press("Close"); XCTAssertNil(shown("value"))
    }

    func testLinksWithAWorker() throws {
        try moveToCloud(); try addPhone(); start(); delegate.model.sendOnce(.typed); XCTAssertNotNil(shown("link")); XCTAssertEqual(shown("link")?.sharingType, NSWindow.SharingType.none); shown("link")?.close(); XCTAssertNil(shown("link"))
        // A device that waits brings its page to the front.
        delegate.sharing.wantsAttention?(.people); XCTAssertEqual(delegate.model.section, .people); XCTAssertNotNil(shown("main")); RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    func testAllowFilling() throws { start(); try choose("Allow Page Filling…"); XCTAssertNil(shown("filling")); mayFill = true; try choose("Allow Page Filling…"); XCTAssertTrue(try stage("filling").has("Page filling is on")) }

    func testShareWithMyMacs() throws {
        start(); try choose("Share With My Macs"); XCTAssertFalse(sharing.state.isOn, "no iCloud Drive"); cloudDrive = dir.appendingPathComponent("cloud"); try FileManager.default.createDirectory(at: cloudDrive!, withIntermediateDirectories: true)
        try choose("Share With My Macs"); wait { self.sharing.state.isOn }; try choose("Share With My Macs"); XCTAssertNotNil(shown("main"))
    }

    func testQuestionsInTheMenu() throws {
        start(); XCTAssertTrue(try XCTUnwrap(statusItem.menu?.items.first).isHidden)
        XCTAssertEqual(send("ask") { $0.name = "Which colour?"; $0.names = ["Red", "Blue"]; $0.reason = "Paint" }?.ok, true)
        wait { self.statusItem.button?.title == "1" }; let item = try XCTUnwrap(statusItem.menu?.items.first); XCTAssertFalse(item.isHidden)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }
}
