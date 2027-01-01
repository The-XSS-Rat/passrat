import AppKit
import Combine
import PassRatCore
import SwiftUI

/// What this program was started for. Nothing means the app itself, otherwise this ends with a code for the one who started it.
enum Start {
    static func helper(_ arguments: [String], mcp: () -> Void = { MCP.run() }, wait: (String) -> (text: String, ok: Bool) = { Waiter.run(id: $0) }, chrome: (String) -> Void = { ChromeHost.run(caller: $0) }) -> Int32? {
        let first = arguments.dropFirst().first
        if first == "mcp" { mcp(); return 0 }
        // An agent runs this in the background to hear when its question has an answer.
        if arguments.count == 3, first == "wait" {
            let result = wait(arguments[2])
            print(result.text)
            return result.ok ? 0 : 1
        }
        // Chrome starts a native messaging host with the address of the extension that asked.
        if let first, first.hasPrefix("chrome-extension://") { chrome(first); return 0 }
        return nil
    }
}

if let code = Start.helper(CommandLine.arguments) { exit(code) }

/// Counts work that is going on right now, from any thread.
final class Counter {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func start() { lock.withLock { count += 1 } }
    func stop() { lock.withLock { count -= 1 } }
    func during<T>(_ work: () throws -> T) rethrows -> T {
        start()
        defer { stop() }
        return try work()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private var service: Service!
    private(set) var sharing: ShareModel!
    private var join: JoinModel!
    private(set) var model: AppModel!
    /// What the app is made of. Tests use their own folder and keys, and an app that isn't really there.
    struct Parts {
        var folder = Socket.folder
        var app = Bundle.main.bundleURL
        var installer = Installer(app: Bundle.main.bundleURL)
        var vault: (URL) throws -> Vault = Vault.openOnThisMac
        var sharing: (Vault, URL) throws -> Sharing = { try Sharing.openOnThisMac(vault: $0, directory: $1, openCloud: R2Keychain.open) }
        var member: (Vault, URL) throws -> Member = JoinModel.member
        var phones: (URL) throws -> Phones = { try Phones(directory: $0) }
        var github = GitHubModel.Outside()
        var updater: (URL) -> Updater? = { Updater(app: $0) }
        /// How long the person has to answer about a command, a passkey and a sign-up form.
        var patience: (run: TimeInterval, passkey: TimeInterval, signUp: TimeInterval) = (120, 120, 600)
    }
    private let parts: Parts
    init(_ parts: Parts = Parts()) { self.parts = parts }
    /// PassRat can't start, and why. Without a text the person chose to quit.
    private struct Stop: Error { var title = "PassRat can't start"; var text: String? }

    private var installer: Installer { parts.installer }
    private lazy var setup = SetupModel(installer)
    private var windows: [String: NSWindow] = [:]
    private var watching: AnyCancellable?
    private(set) var desk: QuestionDesk!
    private var phoneQuestions: PhoneQuestions?
    private let questionItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private lazy var updater = parts.updater(parts.app)
    private let lockItem = NSMenuItem(title: "Lock Now", action: nil, keyEquivalent: "")
    private let emptyItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let versionItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// Requests from Claude or Chrome that are being handled, such as a fill that waits for Touch ID.
    private let requests = Counter()
    private var lastUse = LastUse()

    func applicationDidFinishLaunching(_ note: Notification) {
        do { try start() } catch {
            let stop = error as? Stop ?? Stop(text: error.localizedDescription)
            guard let text = stop.text else { return Surroundings.exit(0) }
            Surroundings.activate()
            let alert = NSAlert()
            alert.messageText = stop.title
            alert.informativeText = text
            _ = Surroundings.confirm(alert)
            Surroundings.exit(1)
        }
    }

    private func start() throws {
        try prepare()
        let folder = parts.folder

        service = Service(vault: try parts.vault(folder), book: AgentBook(directory: folder), log: ActivityLog(directory: folder), codeSites: CodeSites(directory: folder), questions: QuestionBook(directory: folder))
        sharing = ShareModel(try parts.sharing(service.vault, folder))
        join = JoinModel(try parts.member(service.vault, folder))
        service.openMailbox(in: folder, sharing)
        // Without its file PassRat works as before, only without alerts.
        if let phones = try? parts.phones(folder) {
            sharing.phones = PhoneModel(phones) { [sharing] in try sharing!.placeForPhones() }
            service.bell = PhoneBell(phones)
            phoneQuestions = PhoneQuestions(phones, service.questions, service.log) { [sharing] in try sharing!.placeForPhones().store }
            sharing.phones?.changed = { [weak self] in self?.phoneQuestions?.changed() }
        }
        service.questions.added = { [weak service] question in
            guard !question.isNote else { return } // `told` alerts about those
            service?.bell?.watch(.question) { service?.questions.isOpen(question.id) == true }
        }
        service.showEntryBox = { [weak self] site, username in
            guard let self, self.entry(site, username, fromClaude: true) else { return false }
            self.alertWhileOpen("entry")
            return true
        }
        service.showSecretBox = { [weak self] project, environment, name, agent in
            guard let self, self.secretEntry(project.id, environment, name, agent) else { return false }
            self.alertWhileOpen("entry")
            return true
        }
        service.showAccess = { [weak self] ask in
            // One at a time, so an agent can't keep swapping what the person is reading.
            guard let self, self.model.access == nil else { return }
            self.model.access = ask
            self.open(.agents)
            self.alertWhile(.access) { [weak self] in self?.model.access == ask }
        }
        service.showLink = { [weak self] ask in
            // One at a time, so an agent can't keep swapping what the person is reading.
            guard let self, self.model.link == nil else { return }
            self.model.link = ask
            self.open(.agents)
            self.alertWhile(.access) { [weak self] in self?.model.link == ask }
        }
        service.showImport = { [weak self] ask in
            guard let self, self.show("import", "PassRat", secret: true, ImportAskView(ask: ask, vault: self.service.vault, log: self.service.log, unlock: self.service.unlock, close: self.closer("import"))) else { return false }
            self.alertWhileOpen("import")
            return true
        }
        service.askPasskey = { [weak self] in self?.askPasskey($0) ?? .cancel }
        service.askSignUp = { [weak self] in self?.askSignUp($0) }
        service.askToRun = { [weak self] ask in self?.askToRun(ask) ?? .deny }
        desk = QuestionDesk(service.questions)
        service.questions.changed = { [weak self] in DispatchQueue.main.async { self?.desk.reload() }; self?.phoneQuestions?.changed() }
        model = AppModel(service, github: GitHubModel(service, directory: folder, outside: parts.github))
        model.github.start()
        // Personal details stay out of screenshots too.
        watching = model.$section.sink { [weak self] in self?.windows["main"]?.sharingType = $0 == .registration ? .none : .readOnly }
        model.addLogin = { [weak self] in self?.addLogin() }
        model.addCodes = { [weak self] in
            guard let self else { return }
            self.show("codes", "PassRat", secret: true, AddCodesView(vault: self.service.vault, unlock: self.service.unlock, close: self.closer("codes")))
        }
        model.addSecret = { [weak self] in self?.secretEntry($0, $1, $2, nil) }
        model.sendOnce = { [weak self] source in
            guard let self else { return }
            guard self.sharing.worker != nil else { self.open(.links); return }
            self.show("link", "PassRat", secret: true, SendOnceView(model: self.sharing, vault: self.service.vault, source: source, close: self.closer("link")))
        }
        model.newSerial = { [weak self] in
            guard let self else { return }
            self.show("serial", "PassRat", secret: true, NewSerialView(model: self.sharing, app: self.model, close: self.closer("serial")))
        }
        model.newPhone = { [weak self] in
            guard let self, let phones = self.sharing.phones else { return }
            phones.note = ""
            self.show("phone", "PassRat", secret: true, AddPhoneView(model: phones, close: self.closer("phone")))
        }
        model.reveal = { [weak self] title, value in
            guard let self else { return }
            self.windows["value"]?.close()
            self.show("value", "PassRat", secret: true, RevealView(title: title, value: value, close: self.closer("value")))
        }
        dropAllowancesWhenAway()
        let service = self.service!
        guard Socket.serve({ [requests] request, pid in
            requests.during { service.handle(request, fromChrome: request.from == "Chrome" && Surroundings.isChrome(pid)) }
        }) else { throw Stop(text: "PassRat is already running, or its folder can't be used.") }

        // Without an Edit menu, paste does not work in the entry box.
        let main = NSMenu()
        func holder(_ title: String, _ items: [(String, Selector, String)]) {
            let menu = NSMenu(title: title), place = NSMenuItem()
            for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
            place.submenu = menu
            main.addItem(place)
        }
        holder("PassRat", [("Hide PassRat", #selector(NSApplication.hide(_:)), "h"), ("Quit PassRat", #selector(NSApplication.terminate(_:)), "q")])
        holder("Edit", [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")])
        holder("Window", [("Close", #selector(NSWindow.performClose(_:)), "w"), ("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
        NSApp.mainMenu = main

        item = Surroundings.statusItem()
        item.button?.image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: "PassRat")
        let menu = NSMenu()
        questionItem.target = self; questionItem.action = #selector(showQuestions); questionItem.isHidden = true
        menu.addItem(questionItem)
        add(menu, "Open PassRat…", #selector(showMain))
        add(menu, "Add Login…", #selector(addLogin))
        add(menu, "Registration Information…", #selector(showRegistration))
        add(menu, "Import…", #selector(showImport))
        emptyItem.target = self; emptyItem.action = #selector(showGitHub)
        menu.addItem(emptyItem)
        menu.addItem(.separator())
        add(menu, "Allow Page Filling…", #selector(allowFilling))
        add(menu, "Setup…", #selector(showSetup))
        add(menu, "Share With My Macs", #selector(shareNow))
        menu.addItem(.separator())
        lockItem.target = self; lockItem.action = #selector(lockNow)
        menu.addItem(lockItem)
        menu.addItem(versionItem)
        menu.delegate = self
        menu.addItem(withTitle: "Quit PassRat", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        desk.changed = { [weak self] open in
            guard let self else { return }
            let count = open.count
            self.item.length = count > 0 ? NSStatusItem.variableLength : NSStatusItem.squareLength
            self.item.button?.imagePosition = count > 0 ? .imageLeading : .imageOnly
            self.item.button?.title = count > 0 ? "\(count)" : ""
            self.questionItem.title = QuestionDesk.menuTitle(open)
            self.questionItem.isHidden = count == 0
        }
        desk.reload() // still open from before an update
        phoneQuestions?.changed()

        service.vault.changed = { [weak self] in
            DispatchQueue.main.async { NotificationCenter.default.post(name: .vaultChanged, object: nil) }
            guard let self else { return }
            let ids = Set(self.service.vault.projects.flatMap { self.service.vault.secrets(project: $0.id) }.map(\.id))
            self.service.allowances.drop { key, _ in !ids.isSuperset(of: key.secrets) }
            self.sharing.sync()
        }
        sharing.wantsAttention = { [weak self] section in
            self?.open(section)
            self?.alertWhile(.device) { [weak self] in self?.sharing.isAsking == true }
        }
        sharing.sync()
        setup.run()
        // Shown once for each version, because that is when something may need a click.
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        if Surroundings.settings.string(forKey: "setUp") != version {
            Surroundings.settings.set(version, forKey: "setUp")
            showSetup()
        } else if Surroundings.settings.bool(forKey: "couldFill"), !Surroundings.mayFill() { showSetup() }
        Surroundings.settings.removeObject(forKey: "couldFill")
        // The page that was open before an update. Versions before 0.19 saved only that there was one.
        let page = Surroundings.settings.object(forKey: "reopen"), front = Surroundings.settings.bool(forKey: "reopenInFront")
        for key in ["reopen", "reopenInFront"] { Surroundings.settings.removeObject(forKey: key) }
        if let page { open((page as? String).flatMap(Section.init), inFront: front) }
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
            self?.saw(event)
            return event
        }

        updater?.isBusy = { [weak self] in
            guard let self else { return true }
            // The main window can stay open all day, also in front. It comes back on the same page after the update.
            // It only counts while someone is using it or would lose something. The other windows are each for one thing, so those are waited for.
            let main = self.windows["main"], picking = NSApp.modalWindow != nil || NSApp.windows.contains { $0 is NSSavePanel && $0.isVisible }
            let inUse = main != nil && (self.lastUse.isRecent() || main?.attachedSheet != nil || self.model.hasUnsaved || self.service.registration.isEdited)
            return inUse || picking || Unlock.working.value > 0 || self.desk.inUse || self.windows.contains { $0.key != "main" } || self.requests.value > 0 || self.sharing.busy || self.sharing.state.looking || self.join.busy
        }
        updater?.folders = { [weak self] in
            Array(Set([ShareModel.usual?.path, self?.sharing.state.folder].compactMap { $0 })).map { URL(fileURLWithPath: $0) }
        }
        updater?.leaving = { [weak self] in
            guard let self, self.windows["main"] != nil else { return }
            Surroundings.settings.set((self.model.section ?? .logins).rawValue, forKey: "reopen")
            Surroundings.settings.set(NSApp.isActive, forKey: "reopenInFront")
        }
        updater?.tell = { [weak self] title, text in
            guard let self else { return }
            self.show("update", "PassRat", secret: false, NoticeView(title: title, text: text, close: self.closer("update")))
        }
        updater?.start()
    }

    /// Typing or clicking in the main window. The other windows hold an update back while they are open.
    func saw(_ event: NSEvent) { if let main = windows["main"], event.window === main { lastUse.saw(key: event.type == .keyDown) } }

    @objc private func showQuestions() { desk.reload(); desk.show(asked: true) }
    @objc private func lockNow() { service.unlock.close(); service.registration.close() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let ends = service.unlock.isOpen ? service.unlock.ends : nil
        lockItem.isHidden = ends == nil && !service.registration.isOpen
        let empty = service.vault.wanted().count
        emptyItem.isHidden = empty == 0
        emptyItem.title = "Fill In \(empty) Empty \(empty == 1 ? "Secret" : "Secrets")…"
        lockItem.title = "Lock Now"
        if let ends { lockItem.title = "Lock Now (open until \(ends.formatted(.dateTime.weekday(.wide).hour().minute())))" }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        versionItem.title = updater?.waiting == true ? "Update ready. Installs when you're done here." : "Version \(version)"
    }

    /// Checks that nothing from an earlier install is in the way, before the vault is opened.
    private func prepare() throws {
        guard installer.isInApplications else {
            throw Stop(title: "Move PassRat first", text: "Drag PassRat into your Applications folder in Finder, then open it from there.")
        }
        if !installer.locked().isEmpty {
            let alert = NSAlert()
            alert.messageText = "Some PassRat files are locked"
            alert.informativeText = "An earlier install left these files belonging to another user, so PassRat can't use them:\n\n"
                + installer.locked().map(\.path).joined(separator: "\n")
                + "\n\nUnlock makes them yours again. macOS asks for your Mac password. Your saved logins stay."
            alert.addButton(withTitle: "Unlock…")
            alert.addButton(withTitle: "Quit")
            Surroundings.activate()
            guard Surroundings.confirm(alert) else { throw Stop() }
            Surroundings.asAdministrator(installer.unlockCommand())
            guard installer.locked().isEmpty else { throw Stop(text: "The files are still locked, so nothing was changed. Open PassRat to try again.") }
        }
        // An older copy in the other Applications folder: quit it and put it in the Trash.
        let mine = parts.app.standardizedFileURL
        let others = Surroundings.copies().filter { $0.place?.standardizedFileURL != mine }
        others.forEach { $0.quit() }
        for _ in 0..<50 where others.contains(where: { !$0.isGone() }) { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        guard others.allSatisfy({ $0.isGone() }) else { throw Stop(text: "An older PassRat is still running. Quit it from its menu, then open this one again.") }
        installer.olderCopies.forEach(Surroundings.trash)
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool { showMain(); return true }

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector) {
        menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
    }

    /// Returns false when a window of this kind is already open.
    @discardableResult
    private func show<V: View>(_ name: String, _ title: String, secret: Bool, inFront: Bool = true, size: NSSize? = nil, _ view: V) -> Bool {
        if inFront { Surroundings.activate() }
        if let window = windows[name] { window.deminiaturize(nil); Surroundings.appear(window, true); return false }
        let window = makeWindow(view, size: size)
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier(name)
        window.isReleasedWhenClosed = false
        window.delegate = self
        if secret { window.sharingType = .none } // left out of screenshots and screen sharing
        window.center()
        windows[name] = window
        Surroundings.appear(window, inFront)
        return true
    }

    func windowWillClose(_ note: Notification) {
        guard let window = note.object as? NSWindow, let name = window.identifier?.rawValue else { return }
        windows[name] = nil
        window.contentViewController = nil
        if name == "main" { Surroundings.showInDock(false) }
        if name == "run" { answerRun?(.deny) }
        if name == "phone" { sharing.phones?.stop() }
        if name == "passkey" { answerPasskey?(.cancel) }
        if name == "signup" { answerSignUp?(nil) }
    }

    /// Alerts the phone when this still waits and nobody is using the Mac. `waiting` runs on the main thread.
    private func alertWhile(_ alert: PhoneAlert, _ waiting: @escaping () -> Bool) {
        service.bell?.watch(alert) { DispatchQueue.main.sync(execute: waiting) }
    }
    private func alertWhileOpen(_ name: String) {
        alertWhile(.access) { [weak self, weak window = windows[name]] in window != nil && self?.windows[name] === window }
    }

    private func closer(_ name: String) -> () -> Void { { [weak self] in self?.windows[name]?.close() } }

    @discardableResult
    private func entry(_ site: String, _ username: String, fromClaude: Bool) -> Bool {
        show("entry", "Add a login", secret: true,
             EntryView(vault: service.vault, fromClaude: fromClaude, close: closer("entry"), site: site.hasPrefix("name:") ? "" : site, username: username,
                       name: site.hasPrefix("name:") ? String(site.dropFirst(5)) : "", noSite: site.hasPrefix("name:")))
    }

    @objc private func addLogin() { entry("", "", fromClaude: false) }
    @discardableResult
    private func secretEntry(_ project: String, _ environment: String, _ name: String, _ agent: String?) -> Bool {
        show("entry", agent == nil ? "Add a secret" : "\(agent!) asks for a secret", secret: true,
             SecretView(vault: service.vault, agent: agent, close: closer("entry"), project: project, environment: environment, name: name))
    }

    // MARK: The main window

    private func open(_ section: Section?, inFront: Bool = true) {
        if let section { model.section = section }
        model.reload()
        // In the Dock only while this window is open.
        Surroundings.showInDock(true)
        show("main", "PassRat", secret: false, inFront: inFront, size: NSScreen.main.map { startSize(in: NSWindow.contentRect(forFrameRect: $0.visibleFrame, styleMask: .titled).size) },
             MainView(model: model, share: sharing, join: join, setup: setup, allowFilling: { [weak self] in self?.allowFilling() }))
        windows["main"]?.sharingType = model.section == .registration ? .none : .readOnly
    }
    @objc private func showMain() { open(nil) }
    @objc private func showRegistration() { open(.registration) }
    @objc private func showGitHub() { open(.github) }
    @objc private func showImport() { open(.importing) }
    @objc private func showSetup() { open(.setup) }
    /// One click: starts right away when iCloud Drive is on, also on a Mac that uses R2.
    @objc private func shareNow() {
        let state = sharing.state
        if state.isOn ? !state.looking && state.sharedWith.isEmpty : ShareModel.usual != nil { sharing.share(in: ShareModel.usual) }
        open(.storage)
    }

    // MARK: Commands from agents

    private var answerRun: ((RunAnswer) -> Void)?

    /// Called on the agent's own thread. Waits at most two minutes.
    private func askToRun(_ ask: RunAsk) -> RunAnswer {
        let done = DispatchSemaphore(value: 0)
        var given: RunAnswer?
        DispatchQueue.main.async { [self] in
            answerRun = { [self] answer in
                if given == nil {
                    given = answer
                    answerRun = nil
                    windows["run"]?.close()
                    done.signal()
                }
            }
            show("run", "PassRat", secret: false, RunView(ask: ask) { [weak self] in self?.answerRun?($0) })
            alertWhileOpen("run")
        }
        if done.wait(timeout: .now() + parts.patience.run) == .timedOut { DispatchQueue.main.async { [self] in answerRun?(.tooLate) }; done.wait() }
        return DispatchQueue.main.sync { given ?? .deny }
    }

    private var answerPasskey: ((PasskeyChoice) -> Void)?

    /// Called on the request's own thread. A new question closes the one before it, because a page can ask again.
    private func askPasskey(_ question: PasskeyQuestion) -> PasskeyChoice {
        let done = DispatchSemaphore(value: 0)
        var given: PasskeyChoice?, mine: ((PasskeyChoice) -> Void)?
        DispatchQueue.main.async { [self] in
            answerPasskey?(.cancel)
            mine = { [self] answer in
                guard given == nil else { return }
                given = answer
                answerPasskey = nil
                windows["passkey"]?.close()
                // Back to the page, unless PassRat's own window is open.
                if windows.isEmpty { Surroundings.hide() }
                done.signal()
            }
            answerPasskey = mine
            show("passkey", "PassRat", secret: false, PasskeyView(question: question) { mine?($0) })
        }
        if done.wait(timeout: .now() + parts.patience.passkey) == .timedOut { DispatchQueue.main.async { mine?(.cancel) }; done.wait() }
        return DispatchQueue.main.sync { given ?? .cancel }
    }

    private var answerSignUp: ((SignUpChoice?) -> Void)?

    /// Called on the request's own thread. A new question closes the one before it. There is time to fill in the details first.
    private func askSignUp(_ ask: SignUpAsk) -> SignUpChoice? {
        let done = DispatchSemaphore(value: 0)
        var given: SignUpChoice?, mine: ((SignUpChoice?) -> Void)?
        DispatchQueue.main.async { [self] in
            answerSignUp?(nil)
            var answered = false
            mine = { [self] answer in
                guard !answered else { return }
                answered = true
                given = answer
                answerSignUp = nil
                windows["signup"]?.close()
                // Back to the page, unless PassRat's own window is open.
                if windows.isEmpty { Surroundings.hide() }
                done.signal()
            }
            answerSignUp = mine
            show("signup", "PassRat", secret: true, SignUpView(service: service, ask: ask, edit: { [weak self] in self?.open(.registration) }) { mine?($0) })
        }
        if done.wait(timeout: .now() + parts.patience.signUp) == .timedOut { DispatchQueue.main.async { mine?(nil) }; done.wait() }
        return DispatchQueue.main.sync { given }
    }

    private func dropAllowancesWhenAway() {
        let drop: (Notification) -> Void = { [weak self] _ in self?.service.allowances.drop(); self?.service.registration.close() }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main, using: drop)
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: drop)
        }
    }

    @objc private func allowFilling() {
        guard Surroundings.askToFill() else { return }
        // A window, not an alert: an alert greys out the whole PassRat menu until someone closes it.
        show("filling", "PassRat", secret: false, NoticeView(
            title: "Page filling is on",
            text: "PassRat can fill Claude's built-in browser and Google Chrome, after you approve with Touch ID.",
            close: closer("filling")))
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
