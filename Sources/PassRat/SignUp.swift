import AppKit
import PassRatCore
import SwiftUI

/// The registration information is locked until the person unlocks it. It locks again after an hour, with Lock Now, and when
/// the Mac locks or sleeps. This keeps only the fact that it is open, not what is in it.
final class RegistrationLock {
    static let minutes = 60
    private let vault: Vault, unlock: Unlock, lock = NSLock()
    private var until: UInt64 = 0
    /// Called on any thread when it locks.
    static let closed = Notification.Name("registrationClosed")

    /// Something was typed that isn't saved yet.
    var isEdited = false

    init(_ vault: Vault, _ unlock: Unlock) { self.vault = vault; self.unlock = unlock }

    var isOpen: Bool { lock.withLock { unlock.now() < until } }

    /// Asks for Touch ID when it is locked, also when something else was approved earlier today. Not for the main thread.
    func open() throws -> Registration {
        let was = isOpen
        let found = try unlock.with("open your registration information", fresh: !was) { try vault.openRegistration(context: $0) }
        if !was { lock.withLock { until = unlock.now() + UInt64(Self.minutes) * 60_000_000_000 } }
        return found
    }

    func close() {
        lock.withLock { until = 0 }
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.closed, object: self) }
    }

    /// For a view: opens it away from the main thread.
    func open(_ done: @escaping (Result<Registration, Error>) -> Void) {
        DispatchQueue.global().async { [self] in
            let result = Result { try open() }
            DispatchQueue.main.async { done(result) }
        }
    }
}

/// What a page asks for. The address comes from Chrome. The rest comes from the page, so it is only shown and never trusted.
struct SignUpAsk {
    enum Kind: String { case assign, create, register }
    let kind: Kind
    let page: String, username: String
    /// The kinds of box on the form, and whether it has a password box.
    let fields: [Registration.Kind]
    let password: Bool
}
struct SignUpChoice: Equatable {
    /// The login that gets a new password, for `assign`.
    var login: String?
    var username = ""
    /// Exactly what the page may get.
    var details: [String: String] = [:]
}

extension Service {
    /// Makes a password, saves it and puts it in the page. Only for Chrome with PassRat's own extension, and only after the
    /// person clicked in PassRat's window. The password goes straight into the page and is in no reply.
    func signUp(_ request: Request, fromChrome: Bool) -> Reply {
        func no(_ code: String) -> Reply { Reply(ok: false, message: "", code: code) }
        guard fromChrome, request.from == "Chrome", let kind = SignUpAsk.Kind(rawValue: request.action), let page = request.site.flatMap(Origin.ofPage) else { return no("none") }
        let mark = request.mark ?? ""
        guard mark.isEmpty || mark.wholeMatch(of: #/passrat-[0-9a-f]{32}/#) != nil else { return no("none") }
        let withPassword = !mark.isEmpty
        guard withPassword || kind == .register else { return no("noField") }
        if withPassword, let problem = notReady(page, mark) { return problem }

        let kinds = Set((request.fields ?? []).compactMap(Registration.Kind.init)), typed = clean(request.username, 200)
        let ask = SignUpAsk(kind: kind, page: page, username: typed, fields: Registration.Kind.allCases.filter(kinds.contains), password: withPassword)
        guard let choice = askSignUp?(ask) else { return no("cancelled") }
        // Never more than the form asked for.
        let details = choice.details.filter { item in kinds.contains { $0.rawValue == item.key } }
        guard withPassword else {
            log.add(Activity(agent: "Chrome", what: "Filled registration information on \(page)", ok: true))
            return Reply(ok: true, message: "", details: details)
        }

        guard filling.try() else { return no("busy") }
        defer { filling.unlock() }
        // Again, because the page can have changed while the window was open. Nothing is saved when it can't be filled.
        if let problem = notReady(page, mark) { return problem }
        let password = GenerateButton.make(min(max(request.length ?? 24, 12), 24))
        let login: Login
        do {
            if kind == .assign {
                guard let old = vault.login(id: choice.login ?? "") else { return no("notFound") }
                login = try unlock.with("give \(old.username.isEmpty ? old.title : "\(old.username) on \(old.title)") a new password") {
                    try vault.replacePassword(id: old.id, with: password, context: $0)
                }
            } else {
                let name = choice.username.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !vault.list().contains(where: { $0.site == page && $0.username == name }) else { return no("exists") }
                login = try vault.save(site: page, username: name, password: password)
            }
        } catch { return no((error as? PassRatError) == .notApproved ? "notApproved" : "notSaved") }

        let outcome = Surroundings.pid(.chrome).map { Surroundings.filler(.chrome).fill(pid: $0, site: page, newPassword: password, mark: mark) } ?? .noPage
        let who = login.username.isEmpty ? "" : " for \(login.username)"
        log.add(Activity(agent: "Chrome", what: "\(kind == .assign ? "New password" : "New login")\(who) on \(login.title)\(outcome == .filled ? "" : " (saved, not filled)")", ok: outcome == .filled))
        return Reply(ok: outcome == .filled, message: "", code: outcome == .filled ? nil : "savedNotFilled", username: kind == .assign ? nil : login.username, details: details)
    }

    private func notReady(_ page: String, _ mark: String) -> Reply? {
        guard Surroundings.mayFill() else { return Reply(ok: false, message: "", code: "notAllowed") }
        guard let pid = Surroundings.pid(.chrome) else { return Reply(ok: false, message: "", code: "noBrowser") }
        let state = Surroundings.filler(.chrome).check(pid: pid, site: page, mark: mark)
        return state == .ready ? nil : Reply(ok: false, message: "", code: "\(state)")
    }
}

/// Shown when the person picks one of PassRat's items in Chrome's right-click menu, or its key on a sign-up form.
struct SignUpView: View {
    let service: Service
    let ask: SignUpAsk
    let edit: () -> Void
    let answer: (SignUpChoice?) -> Void
    @State var info: Registration?
    @State private var username = ""
    @State private var left: Set<Registration.Kind> = []
    @State private var chosen: String?
    @State private var search = ""
    @State private var problem = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: "key.fill").font(.headline)
            Text(ask.page).foregroundStyle(.secondary).textSelection(.enabled)
            if ask.page.contains("xn--") { words("This address uses look-alike or foreign letters. Make sure it is the real site.").foregroundStyle(.red) }
            switch ask.kind {
            case .assign: assign
            case .create: account
            case .register: register
            }
            if !problem.isEmpty { words(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { answer(nil) }.keyboardShortcut(.cancelAction)
                Button(button, action: go).keyboardShortcut(.defaultAction).disabled(!isReady)
            }
        }
        .padding(20).roomy()
        .onAppear { username = ask.username; if ask.kind == .assign { chosen = logins.first { $0.site == ask.page && (ask.username.isEmpty || $0.username == ask.username) }?.id } else if ask.kind == .register, info != nil || service.registration.isOpen { open() } }
        .onReceive(NotificationCenter.default.publisher(for: RegistrationLock.closed)) { _ in info = nil }
    }

    private var title: String {
        switch ask.kind {
        case .assign: return "Which login gets a new password?"
        case .create: return "New login with a generated password"
        case .register: return "Fill in this sign-up form"
        }
    }
    private var button: String { ask.kind == .register && !ask.password ? "Fill" : "Save and Fill" }

    // MARK: Assign

    private var logins: [Login] { service.vault.replaceable(on: ask.page).filter { search.isEmpty || "\($0.title) \($0.username)".localizedCaseInsensitiveContains(search) } }
    private var picked: Login? { chosen.flatMap(service.vault.login) }

    @ViewBuilder private var assign: some View {
        TextField("Search", text: $search).textFieldStyle(.roundedBorder)
        List(logins, selection: $chosen) { login in
            VStack(alignment: .leading) {
                Text(login.username.isEmpty ? "No username" : login.username)
                Text(login.title).font(.caption).foregroundStyle(login.site == ask.page ? .primary : .secondary)
            }.tag(login.id)
        }.frame(height: 180)
        if let picked, picked.site != ask.page { words("This login is for \(picked.title), not for this page.").foregroundStyle(.orange) }
        words("The password it has now stays under Logins as “Old password”, in case the site doesn't take the new one.").font(.callout).foregroundStyle(.secondary)
    }

    // MARK: A new login

    private var name: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var taken: Bool { service.vault.list().contains { $0.site == ask.page && $0.username == name } }

    @ViewBuilder private var account: some View {
        HStack {
            TextField("Username or email", text: $username).textFieldStyle(.roundedBorder)
            Button("Make One") { username = Self.makeName() }.help("Makes up a username")
        }
        if taken { words("There is already a login with this username here. Use “Generate password and assign to…” for that one.").foregroundStyle(.orange) }
        words("The login is saved right away, so the password can't get lost. If you don't finish signing up, delete it under Logins.").font(.callout).foregroundStyle(.secondary)
    }

    /// Says nothing about the person.
    static func makeName() -> String {
        let first = ["amber", "brisk", "calm", "clever", "copper", "quiet", "rapid", "silver", "sunny", "velvet"], second = ["badger", "comet", "falcon", "harbor", "lantern", "maple", "otter", "pebble", "raven", "willow"]
        return "\(first.randomElement()!)-\(second.randomElement()!)-\(Int.random(in: 1000...9999))"
    }

    // MARK: The person's details

    @ViewBuilder private var register: some View {
        if let info {
            let asked = ask.fields.filter { !info[$0].isEmpty }
            if info.isEmpty {
                words("There is no registration information yet.")
                Button("Fill It In…", action: edit)
                Button("I've Filled It In", action: open).disabled(busy)
            } else {
                if asked.isEmpty { words("PassRat has nothing for the boxes on this form.").foregroundStyle(.secondary) } else {
                    Text("The page gets only what is ticked:").font(.callout)
                    ForEach(asked) { kind in
                        Toggle(isOn: Binding(get: { !left.contains(kind) }, set: { if $0 { left.remove(kind) } else { left.insert(kind) } })) {
                            Text("\(kind.title): ") + Text(info[kind]).foregroundColor(.secondary)
                        }
                    }
                }
                if ask.password { Divider(); Text("Account to save, with a generated password").font(.callout); account }
            }
        } else {
            words("Your registration information is locked.")
            Button("Unlock…", action: open).disabled(busy)
        }
    }

    private func open() {
        busy = true; problem = ""
        service.registration.open { result in
            busy = false
            switch result {
            case .success(let found):
                info = found
                if username.isEmpty { username = Self.account(found, ask.fields) }
            case .failure: problem = "Not unlocked."
            }
        }
    }

    /// What the person most likely signs in with there.
    static func account(_ info: Registration, _ fields: [Registration.Kind]) -> String {
        fields.contains(.username) && !info[.username].isEmpty ? info[.username] : info[.email]
    }

    // MARK: Done

    private var isReady: Bool {
        switch ask.kind {
        case .assign: return picked != nil
        case .create: return !name.isEmpty && !taken
        case .register: return !busy && info.map { !$0.isEmpty } == true && (ask.password ? !name.isEmpty && !taken : !details.isEmpty)
        }
    }
    private var details: [String: String] {
        guard ask.kind == .register, let info else { return [:] }
        return Dictionary(uniqueKeysWithValues: ask.fields.filter { !left.contains($0) && !info[$0].isEmpty }.map { ($0.rawValue, info[$0]) })
    }
    private func go() { answer(SignUpChoice(login: ask.kind == .assign ? chosen : nil, username: ask.kind == .assign ? "" : name, details: details)) }
}

/// The page in PassRat's own window. Locked each time it opens, unless it was unlocked in the last hour.
struct RegistrationView: View {
    let service: Service
    @State var info: Registration?
    @State private var saved = Registration()
    @State private var note = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            words("PassRat fills this in on sign-up forms in Chrome. Click the key in a box of the form, or right-click a box and choose PassRat. You see what the page gets first.").foregroundStyle(.secondary)
            if info != nil {
                Form {
                    ForEach(Registration.Kind.typed) { kind in
                        TextField(kind.title, text: Binding(get: { info?[kind] ?? "" }, set: { info?[kind] = $0; note = "" }), prompt: kind == .birthday ? Text("1990-12-31") : nil)
                    }
                }.frame(maxWidth: 460)
                if let problem = info?.problem { words(problem).foregroundStyle(.red) } else if !note.isEmpty { words(note).foregroundStyle(.secondary) }
                HStack {
                    Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(info?.problem != nil || info?.tidy == saved)
                    Button("Lock") { service.registration.close() }
                }
                words("Leave empty what you don't want to fill in. It locks after an hour, and when this Mac locks or sleeps.").font(.caption).foregroundStyle(.secondary)
            } else {
                Label("Locked", systemImage: "lock.fill").font(.title2)
                words("It is encrypted like your passwords. Claude and other agents can't ask for it.").foregroundStyle(.secondary)
                Button("Unlock…", action: open).disabled(busy)
                if !note.isEmpty { words(note).foregroundStyle(.red) }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .onAppear { if service.registration.isOpen { open() } }
        .onDisappear { info = nil; service.registration.isEdited = false }
        .onChange(of: info.map { $0.tidy != saved } ?? false) { service.registration.isEdited = $1 }
        .onReceive(NotificationCenter.default.publisher(for: RegistrationLock.closed)) { _ in info = nil; note = "" }
        .onReceive(Timer.publish(every: Surroundings.pause(20), on: .main, in: .common).autoconnect()) { _ in if info != nil, !service.registration.isOpen { service.registration.close() } }
    }

    private func open() {
        busy = true; note = ""
        service.registration.open { result in
            busy = false
            switch result {
            case .success(let found): info = found; saved = found
            case .failure: note = "Not unlocked."
            }
        }
    }

    private func save() {
        // Nothing to save once the page is locked.
        if let info {
            do { try service.vault.saveRegistration(info); self.info = info.tidy; saved = info.tidy; note = "Saved." } catch { note = error.localizedDescription }
        }
    }
}
