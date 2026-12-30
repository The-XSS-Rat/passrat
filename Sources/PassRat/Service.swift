import AppKit
import LocalAuthentication
import PassRatCore

/// What Claude can ask for. Replies are fixed sentences plus site names and usernames:
/// nothing here puts a password, or an error made from one, into a reply.
struct Request: Codable {
    var action: String; var site: String?; var username: String?; var id: String?; var browser: String?
    /// Who asks: an agent's token, or "Chrome" for the extension. Nothing means Claude's own connection.
    var token: String?; var from: String?
    var project: String?; var environment: String?; var name: String?; var names: [String]?
    var command: [String]?; var folder: String?; var path: String?; var seconds: Int?; var reason: String?
    /// The id of the project in the Claude app that the agent says it works in.
    var claude: String?
    var pointers: [Pointer]?
    var passkey: PasskeyAsk?
    /// For a sign-up form: the kinds of box on it, the class on the password boxes, and how long a password may be there.
    var fields: [String]?; var mark: String?; var length: Int?
}
/// `message` is written for Claude. `code` is for the Chrome extension, which has its own wording for the person.
struct Reply: Codable { var ok: Bool; var message: String; var logins: [Login]?; var code: String?; var passkeys: [Passkey]?; var passkey: PasskeyAnswer?
    /// What the person chose to fill in on a sign-up form. A password is never in here.
    var username: String?; var details: [String: String]?
}

final class Service {
    let vault: Vault
    var showEntryBox: ((_ site: String, _ username: String) -> Bool)?
    var showSecretBox: ((_ project: Project, _ environment: String, _ name: String, _ agent: String) -> Bool)?
    var showAccess: ((AccessAsk) -> Void)?
    var showLink: ((LinkAsk) -> Void)?
    var showImport: ((ImportAsk) -> Bool)?
    /// Shows a command for approval and waits for the answer.
    var askToRun: ((RunAsk) -> RunAnswer)?
    let book: AgentBook
    let log: ActivityLog
    let allowances = Allowances()
    let unlock = Unlock()
    let questions: QuestionBook
    /// Alerts the person's phone. Nothing when no phone can be alerted.
    var bell: PhoneBell?
    /// Shows a site's question about a passkey and waits for the answer.
    /// How long Touch ID stays open for a fill, and for a command that was allowed.
    var patience: (fill: TimeInterval, run: TimeInterval) = (120, 60)
    var askPasskey: ((PasskeyQuestion) -> PasskeyChoice)?
    /// Shows what a page's sign-up form gets and waits for the answer.
    var askSignUp: ((SignUpAsk) -> SignUpChoice?)?
    let registration: RegistrationLock
    let filling = NSLock()
    let asking = NSLock()

    init(vault: Vault, book: AgentBook, log: ActivityLog, questions: QuestionBook = QuestionBook()) { self.questions = questions; self.vault = vault; self.book = book; self.log = log; registration = RegistrationLock(vault, unlock) }

    /// `fromChrome` is only true when Chrome itself started the helper that asks, not when something says it is Chrome.
    func handle(_ request: Request, fromChrome: Bool = false) -> Reply {
        guard let agent = book.agent(token: request.token) else {
            return Reply(ok: false, message: "PassRat doesn't know this agent. It may have been removed. The person can add it again in PassRat, under Agents.")
        }
        if ["ask", "notify", "answer", "withdraw"].contains(request.action) { return handleQuestion(request, agent) }
        let isLogin = ["match", "list", "add", "fill", "passkeyCreate", "passkeyGet", "assign", "create", "register"].contains(request.action)
        guard agent.logins || !isLogin else { return Reply(ok: false, message: "This agent may not use logins. The person can allow it in PassRat, under Agents.") }
        if !isLogin { return handleProjects(request, agent) }
        let reply = handleLogins(request, fromChrome: fromChrome)
        if request.action == "fill" {
            log.add(Activity(agent: request.from ?? agent.name, what: "Fill \(vault.login(id: request.id ?? "").map { "\($0.username) on \($0.title)" } ?? "a login")\(reply.ok ? "" : " (not filled)")", ok: reply.ok))
        }
        return reply
    }

    func handleLogins(_ request: Request, fromChrome: Bool) -> Reply {
        switch request.action {
        case "match": // the Chrome extension, for the page the person is on
            guard let site = Origin.normalize(request.site ?? "") else { return Reply(ok: false, message: PassRatError.badSite.localizedDescription, code: "badSite") }
            let logins = vault.list().filter { $0.site == site }
            if !logins.isEmpty, Surroundings.mayFill(), let pid = Surroundings.pid(.chrome) { Surroundings.wake(pid) }
            let passkeys = request.passkey.map { vault.passkeys(for: $0, page: site) }
            return Reply(ok: true, message: "", logins: logins, passkeys: passkeys)
        case "passkeyCreate", "passkeyGet": return passkey(request, fromChrome: fromChrome)
        case "assign", "create", "register": return signUp(request, fromChrome: fromChrome)
        case "list":
            // Only once allowed: asking earlier would pop up a system question out of nowhere.
            if Surroundings.mayFill() { for browser in Browser.allCases { if let pid = Surroundings.pid(browser) { Surroundings.wake(pid) } } }
            let logins = vault.list()
            return Reply(ok: true, message: logins.isEmpty ? "The vault is empty." : "\(logins.count) saved.", logins: logins)
        case "add": return add(request)
        case "fill": return fill(request, byPerson: fromChrome && request.from == "Chrome" && request.browser == Browser.chrome.rawValue)
        default: return Reply(ok: false, message: "Unknown request.")
        }
    }

    private func add(_ request: Request) -> Reply {
        let site: String
        if let name = request.name, request.site == nil {
            guard let named = Origin.named(name) else { return Reply(ok: false, message: PassRatError.badLoginName.localizedDescription) }
            site = named
        } else {
            guard let address = Origin.normalize(request.site ?? "") else { return Reply(ok: false, message: PassRatError.badSite.localizedDescription) }
            site = address
        }
        let username = String((request.username ?? "").prefix(200))
        let shown = DispatchQueue.main.sync { showEntryBox?(site, username) ?? false }
        return shown
            ? Reply(ok: true, message: "The secret entry box is open on the person's Mac for \(site.hasPrefix("name:") ? String(site.dropFirst(5)) : site). They type the password there. Call list_logins later to see whether it was saved.")
            : Reply(ok: false, message: "An entry box is already open. The person needs to finish or close it first.")
    }

    private func fill(_ request: Request, byPerson: Bool) -> Reply {
        guard filling.try() else { return Reply(ok: false, message: "Another fill is waiting for approval.", code: "busy") }
        defer { filling.unlock() }
        guard let login = vault.login(id: request.id ?? "") else { return Reply(ok: false, message: PassRatError.notFound.localizedDescription, code: "notFound") }
        guard login.hasSite else { return Reply(ok: false, message: "\(login.title) has no website, so PassRat never fills it. The person can copy or show it in PassRat, under Logins.", code: "noPage") }
        // The extension also says which page it is on. It must be the login's own site.
        if let site = request.site, site != login.site { return Reply(ok: false, message: "That login belongs to another site.", code: "noPage") }
        guard login.ready else { return Reply(ok: false, message: PassRatError.notReady.localizedDescription, code: "notReady") }
        guard let browser = Browser(rawValue: request.browser ?? "claude") else { return Reply(ok: false, message: "browser must be claude or chrome.") }
        guard Surroundings.mayFill() else {
            return Reply(ok: false, message: "PassRat is not allowed to fill pages yet. The person can turn it on from the PassRat menu: Allow Page Filling.", code: "notAllowed")
        }
        guard let pid = Surroundings.pid(browser) else { return Reply(ok: false, message: "\(browser.title) is not running, or its signature could not be confirmed.", code: "noBrowser") }
        let before = Surroundings.filler(browser).check(pid: pid, site: login.site)
        guard before == .ready else { return explain(before, login, browser) }

        let who = login.username.isEmpty ? "" : " for \(login.username)", reason = "fill the password\(who) on \(login.site) in \(browser.title)"
        func open() throws -> (login: Login, password: String) {
            // A click on the key in Chrome is the person. Whatever Claude asks for still needs its own approval.
            if byPerson { return try unlock.with(reason) { try vault.openPassword(id: login.id, context: $0) } }
            let context = LAContext()
            context.localizedReason = reason
            let timeout = DispatchWorkItem { context.invalidate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + patience.fill, execute: timeout)
            defer { timeout.cancel(); context.invalidate() }
            let asking = Counter()
            return try asking.during {
                bell?.watch(.access) { asking.value > 0 }
                return try vault.openPassword(id: login.id, context: context)
            }
        }
        guard let opened = try? open() else {
            return Reply(ok: false, message: "Not filled: the person did not approve it within two minutes, or this login could not be opened. Ask them before trying again.", code: "notApproved")
        }
        guard opened.login == login else { return Reply(ok: false, message: "The login changed while waiting. Nothing was filled.", code: "notFound") }
        return explain(Surroundings.filler(browser).fill(pid: pid, site: opened.login.site, password: opened.password), login, browser)
    }

    func explain(_ outcome: FillOutcome, _ login: Login, _ browser: Browser) -> Reply {
        var reply = sentence(outcome, login, browser)
        reply.code = "\(outcome)"
        return reply
    }

    private func sentence(_ outcome: FillOutcome, _ login: Login, _ browser: Browser) -> Reply {
        let where_ = "\(login.site) in \(browser.title)"
        switch outcome {
        case .filled: return Reply(ok: true, message: "Filled the password on \(where_). Submit the form now. Do not read the password box or run scripts on this page while it is filled.")
        case .ready: return Reply(ok: false, message: "Nothing was filled.")
        case .noPage: return Reply(ok: false, message: "No open page matches \(where_) exactly. Show the browser with that login page in front, then try again. A password is never filled on a different address.")
        case .noField: return Reply(ok: false, message: "The page \(where_) has no visible password box yet. Go to the step that asks for the password.")
        case .severalFields: return Reply(ok: false, message: "The page \(where_) shows more than one password box, so nothing was filled. The person should type it themself.")
        case .embedded: return Reply(ok: false, message: "The login box for \(where_) sits inside another website, so nothing was filled. Open \(login.site) directly.")
        case .refusedByPage: return Reply(ok: false, message: "The page did not take the password properly. The person should check the box and type it themself.")
        }
    }
}
