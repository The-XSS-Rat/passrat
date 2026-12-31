import LocalAuthentication
import SwiftUI

struct RootView: View {
    @ObservedObject var model: PhoneModel

    var body: some View {
        if let broken = model.broken {
            ContentUnavailableView("PassRat can't open the vault", systemImage: "exclamationmark.lock", description: Text(broken))
        } else if !model.unlocked {
            VStack(spacing: 24) {
                Image(systemName: "key.fill").font(.system(size: 56)).foregroundStyle(.tint)
                Text("PassRat is locked").font(.title2.bold())
                Button("Unlock") { model.unlock() }.buttonStyle(.borderedProminent).controlSize(.large)
                Text(model.note).foregroundStyle(.secondary)
            }
            .padding()
        } else if model.state == .joined {
            TabView {
                NavigationStack { LoginsView(model: model) }.tabItem { Label("Logins", systemImage: "key") }
                NavigationStack { CodesView(model: model) }.tabItem { Label("Codes", systemImage: "lock.badge.clock") }
                NavigationStack { ProjectsView(model: model) }.tabItem { Label("Projects", systemImage: "folder") }
                NavigationStack { MailboxView(model: model) }.tabItem { Label("Mailbox", systemImage: "envelope") }
                NavigationStack { DeviceView(model: model) }.tabItem { Label("This iPhone", systemImage: "iphone") }
            }
        } else {
            NavigationStack { if case .joining(let number) = model.state { WaitingView(model: model, number: number) } else { JoinView(model: model) } }
        }
    }
}

struct Problem: View {
    @ObservedObject var model: PhoneModel
    var body: some View { if !model.note.isEmpty { Section { Text(model.note).foregroundStyle(.red) } } }
}

// MARK: First use

struct JoinView: View {
    @ObservedObject var model: PhoneModel
    @State private var serial = ""
    @State private var scanning = false

    var body: some View {
        Form {
            if model.state == .cutOff { Section { Label("This iPhone's access was removed on your Mac. Everything shared with it was deleted here.", systemImage: "iphone.slash") } }
            Section {
                Text("1. On your Mac, open PassRat, then Devices, and make a serial key for this iPhone.")
                Text("2. Choose what this iPhone may use.")
                Text("3. Scan the QR code your Mac shows next to the key, or paste the key below.")
            } footer: { Text("A serial key works once. This iPhone gets only what you chose.") }
            Section {
                Button { scanning = true } label: { Label("Scan QR Code", systemImage: "qrcode.viewfinder") }.disabled(model.busy)
            }
            Section("Serial key") {
                TextField("PR1-…", text: $serial, axis: .vertical).font(.body.monospaced()).lineLimit(2...6)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.oneTimeCode)
                PasteButton(payloadType: String.self) { texts in DispatchQueue.main.async { serial = texts.first ?? "" } }
            }
            if model.state != .cutOff { SyncProblem(model: model) }
            Problem(model: model)
            Section {
                Button { model.join(serial) } label: { HStack { Text("Join"); if model.busy { Spacer(); ProgressView() } } }
                    .disabled(serial.isEmpty || model.busy)
            }
        }
        .sheet(isPresented: $scanning) { ScannerView { serial = $0; model.join($0) } }
        .navigationTitle("PassRat")
    }
}

struct WaitingView: View {
    @ObservedObject var model: PhoneModel
    let number: String?
    @State private var stopping = false

    var body: some View {
        Form {
            Section {
                if let number {
                    Text("Approve this iPhone on your Mac").font(.headline)
                    Text(number).font(.largeTitle.monospacedDigit().bold())
                    Text("Approve it only if your Mac shows this number.").foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 12) { ProgressView(); Text("Waiting for your Mac. Keep PassRat open there.") }
                }
            }
            SyncProblem(model: model)
            Problem(model: model)
            Section { Button("Stop", role: .destructive) { stopping = true }.disabled(model.busy) }
        }
        .navigationTitle("Almost there")
        .confirmationDialog("Stop joining?", isPresented: $stopping, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { model.erase() }
        } message: { Text("This serial key can't be used again. You make a new one on your Mac.") }
    }
}

struct SyncProblem: View {
    @ObservedObject var model: PhoneModel
    var body: some View { if let problem = model.problem { Section { Text(problem).foregroundStyle(.red) } } }
}

// MARK: This iPhone

struct DeviceView: View {
    @ObservedObject var model: PhoneModel
    @State private var erasing = false

    var body: some View {
        Form {
            Section {
                Label("Joined", systemImage: "checkmark.circle.fill")
                Button("Check for Changes") { model.sync() }
                LabeledContent("Add, change and delete", value: model.edits == nil ? "Off" : "On")
            } footer: { Text("Your Mac decides what is on this iPhone, and whether you can change it here. Both are under Devices there, with Edit. PassRat must be open on the Mac to send and receive changes.") }
            SyncProblem(model: model)
            ChangesSection(model: model)
            Section("If you lose this iPhone") {
                Text("On your Mac, open PassRat, then Devices, and remove this iPhone. It then gets nothing new, and it deletes everything the next time PassRat is opened with internet.")
                Text("Then change the passwords that were on it.")
            }
            Problem(model: model)
            Section {
                Button("Erase From This iPhone", role: .destructive) { erasing = true }.disabled(model.busy)
            } footer: { Text("Your Mac keeps everything. Remove this iPhone there too.") }
        }
        .navigationTitle("This iPhone")
        .confirmationDialog("Erase PassRat on this iPhone?", isPresented: $erasing, titleVisibility: .visible) {
            Button("Erase", role: .destructive) { model.erase() }
        } message: { Text("To use it here again you need a new serial key.") }
    }
}

// MARK: Logins

struct LoginsView: View {
    @ObservedObject var model: PhoneModel
    @State private var search = ""
    @State private var adding = false

    private var shown: [Login] { search.isEmpty ? model.logins : model.logins.filter { $0.title.localizedCaseInsensitiveContains(search) || $0.username.localizedCaseInsensitiveContains(search) } }

    var body: some View {
        List {
            ForEach(shown) { login in
                NavigationLink { LoginView(model: model, login: login) } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(login.title.replacingOccurrences(of: "https://", with: "")).font(.headline)
                            Text(login.username).foregroundStyle(.secondary)
                        }
                        if model.vault?.isWaiting(id: login.id) == true { Spacer(); WaitingMark() }
                    }
                }
            }
        }
        .overlay {
            if model.logins.isEmpty {
                ContentUnavailableView("No logins yet", systemImage: "key", description: Text("Share logins with this iPhone on your Mac, under Devices."))
            } else if shown.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search)
        .refreshable { model.sync() }
        .toolbar { if model.edits?.logins == true { Button("Add Login", systemImage: "plus") { adding = true } } }
        .sheet(isPresented: $adding) { LoginForm(model: model) }
        .navigationTitle("Logins")
    }
}

struct LoginView: View {
    @ObservedObject var model: PhoneModel
    let login: Login
    @State private var editing: Opened?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                LabeledContent("Username", value: login.username)
                Button("Copy Username") { PhoneModel.copy(login.username) }
            }
            SecretSection(model: model, what: "password", title: login.title, ready: login.ready) { try model.vault?.openPassword(id: login.id, context: $0).password ?? "" }
            if let version = login.version { Section { Text("There are two passwords for this login. This one was \(version). \(model.edits == nil ? "Choose which one to keep on a Mac." : "To keep only this one, tap Edit and Save.")") } }
            if login.hasSite, let url = URL(string: login.site) { Section { Link("Open \(login.title)", destination: url) } }
            if model.edits != nil {
                ChangeButtons(model: model, id: login.id, title: login.title, ready: login.ready) {
                    var value = ""
                    model.approve("edit \(login.title)") { value = try model.vault?.openPassword(id: login.id, context: $0).password ?? "" } done: { if $0 { editing = Opened(value: value) } }
                }
            }
            Problem(model: model)
        }
        .navigationTitle(login.title.replacingOccurrences(of: "https://", with: ""))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { LoginForm(model: model, old: login, password: $0.value) }
        .onChange(of: model.logins) { _, now in if !now.contains(where: { $0.id == login.id }) { dismiss() } }
    }
}

/// Copies or shows one value, after Face ID each time.
struct SecretSection: View {
    @ObservedObject var model: PhoneModel
    let what, title: String
    let ready: Bool
    let open: (LAContext) throws -> String
    @State private var shown: String?
    @State private var copied = false

    var body: some View {
        Section {
            if ready {
                if let shown { Text(shown).font(.body.monospaced()).privacySensitive() }
                Button(copied ? "Copied" : "Copy \(what.capitalized)") {
                    var value = ""
                    model.approve("copy the \(what) for \(title)") { value = try open($0) } done: { if $0 { PhoneModel.copy(value); copied = true } }
                }
                Button(shown == nil ? "Show \(what.capitalized)" : "Hide \(what.capitalized)") {
                    if shown != nil { shown = nil; return }
                    var value = ""
                    model.approve("show the \(what) for \(title)") { value = try open($0) } done: { if $0 { shown = value } }
                }
            } else { Text("A Mac that has this \(what) has to share it with this iPhone again.") }
        } footer: { if ready { Text("A copied \(what) is cleared after 45 seconds. Until then other apps can paste it.") } }
        .task(id: shown) { if shown != nil { try? await Task.sleep(for: .seconds(30)); if !Task.isCancelled { shown = nil } } }
        .task(id: copied) { if copied { try? await Task.sleep(for: .seconds(3)); copied = false } }
    }
}

// MARK: Sign-up inbox

/// The mails in the Mac's sign-up inbox. Strangers write them, so all of it is plain text: nothing loads or opens.
struct MailboxView: View {
    @ObservedObject var model: PhoneModel

    var body: some View {
        List(model.mails) { mail in
            NavigationLink { MailView(mail: mail) } label: {
                VStack(alignment: .leading) {
                    Text(verbatim: mail.title).font(.headline).lineLimit(2)
                    Text(verbatim: mail.from).foregroundStyle(.secondary).lineLimit(1)
                    Text(verbatim: mail.at.formatted(date: .abbreviated, time: .shortened)).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .overlay {
            if model.mails.isEmpty { ContentUnavailableView("No mails yet", systemImage: "envelope", description: Text("New ones appear while PassRat is open.")) }
        }
        .refreshable { model.sync() }
        .navigationTitle("Mailbox")
    }
}

struct MailView: View {
    let mail: Mail

    /// `verbatim`, so nothing in a mail turns into a link or other markup.
    var body: some View {
        List {
            Section {
                LabeledContent("From") { Text(verbatim: mail.from) }
                LabeledContent("To") { Text(verbatim: mail.to) }
                LabeledContent("Date") { Text(verbatim: mail.at.formatted(date: .abbreviated, time: .shortened)) }
                Text(verbatim: mail.title).font(.headline)
            }
            Section { Text(verbatim: mail.text) }
            if !mail.links.isEmpty { Section("Links") { ForEach(Array(mail.links.enumerated()), id: \.offset) { link in Text(verbatim: link.element).font(.callout) } } }
            if !mail.attachments.isEmpty { Section("Attachments, not kept") { ForEach(Array(mail.attachments.enumerated()), id: \.offset) { name in Text(verbatim: name.element) } } }
        }
        .textSelection(.enabled)
        .navigationTitle("Mail")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private extension Mail { var title: String { subject.isEmpty ? "No subject" : subject } }

// MARK: Sign-in codes

/// The accounts from an authenticator app that the Mac shares with this iPhone. It makes the codes itself, also without internet.
struct CodesView: View {
    @ObservedObject var model: PhoneModel
    @State private var search = ""

    private var shown: [CodeAccount] { search.isEmpty ? model.codes : model.codes.filter { "\($0.issuer) \($0.account)".localizedCaseInsensitiveContains(search) } }

    var body: some View {
        List(shown) { code in
            NavigationLink { CodeView(model: model, account: code) } label: {
                VStack(alignment: .leading) {
                    Text(code.title).font(.headline)
                    if !code.issuer.isEmpty && !code.account.isEmpty { Text(code.account).foregroundStyle(.secondary) }
                }
            }
        }
        .overlay {
            if model.codes.isEmpty {
                ContentUnavailableView("No sign-in codes yet", systemImage: "lock.badge.clock", description: Text("On your Mac, open Devices, choose Edit next to this iPhone and turn on All sign-in codes."))
            } else if shown.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search)
        .refreshable { model.sync() }
        .navigationTitle("Sign-in codes")
    }
}

/// Shows the code of this moment after Face ID, for 30 seconds.
struct CodeView: View {
    @ObservedObject var model: PhoneModel
    let account: CodeAccount
    @State private var shown: Digits?
    @State private var copied = false
    @Environment(\.dismiss) private var dismiss

    private struct Digits: Equatable {
        let now: String, seconds: Int, next: String, from = Date()
        func text(at date: Date) -> String { left(at: date) > 0 ? now : next }
        func left(at date: Date) -> Int { seconds - Int(date.timeIntervalSince(from)) }
    }

    var body: some View {
        Form {
            if !account.issuer.isEmpty && !account.account.isEmpty { Section { LabeledContent("Account", value: account.account) } }
            Section {
                if let shown {
                    TimelineView(.periodic(from: shown.from, by: 1)) { time in
                        let text = shown.text(at: time.date), left = shown.left(at: time.date)
                        VStack(alignment: .leading) {
                            Text(text.count == 6 ? "\(text.prefix(3)) \(text.suffix(3))" : text).font(.system(size: 44, weight: .semibold, design: .monospaced)).privacySensitive()
                                .accessibilityLabel(text.map(String.init).joined(separator: " "))
                            Text(left > 0 ? "Changes in \(left) second\(left == 1 ? "" : "s")" : "New code").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
                Button(copied ? "Copied" : "Copy Code") {
                    if let shown { PhoneModel.copy(shown.text(at: Date())); copied = true } else { open("copy") { PhoneModel.copy($0.now); copied = true } }
                }
                Button(shown == nil ? "Show Code" : "Hide Code") { if shown == nil { open("show") { shown = $0 } } else { shown = nil } }
            } footer: { Text("A copied code is cleared after 45 seconds. If a site says the code is wrong, check that this iPhone sets its clock automatically.") }
            Problem(model: model)
        }
        .navigationTitle(account.title).navigationBarTitleDisplayMode(.inline)
        .task(id: shown) { if shown != nil { try? await Task.sleep(for: .seconds(30)); if !Task.isCancelled { shown = nil } } }
        .task(id: copied) { if copied { try? await Task.sleep(for: .seconds(3)); copied = false } }
        .onChange(of: model.codes) { _, now in if !now.contains(where: { $0.id == account.id }) { dismiss() } }
    }

    private func open(_ what: String, _ then: @escaping (Digits) -> Void) {
        var made: Digits?
        model.approve("\(what) the sign-in code for \(account.title)") {
            if let code = try model.vault?.code(id: account.id, context: $0) { made = Digits(now: code.now, seconds: code.seconds, next: code.next) }
        } done: { if $0, let made { then(made) } }
    }
}

// MARK: Projects

struct ProjectsView: View {
    @ObservedObject var model: PhoneModel
    var body: some View {
        List(model.projects) { project in NavigationLink(project.name) { ProjectView(model: model, project: project) } }
            .overlay { if model.projects.isEmpty { ContentUnavailableView("No projects", systemImage: "folder", description: Text("Share projects with this iPhone on your Mac, under Devices.")) } }
            .navigationTitle("Projects")
    }
}

struct ProjectView: View {
    @ObservedObject var model: PhoneModel
    let project: Project
    @State private var adding = false

    var body: some View {
        List {
            ForEach(project.environments, id: \.self) { environment in
                let secrets = model.vault?.secrets(project: project.id, environment: environment) ?? []
                if !secrets.isEmpty {
                    Section(environment) {
                        ForEach(secrets) { secret in
                            NavigationLink { SecretView(model: model, secret: secret) } label: {
                                HStack { Text(secret.name); if model.vault?.isWaiting(id: secret.id) == true { Spacer(); WaitingMark() } }
                            }
                        }
                    }
                }
            }
        }
        .overlay { if model.vault?.secrets(project: project.id).isEmpty != false { ContentUnavailableView("No secrets", systemImage: "key") } }
        .toolbar { if model.edits?.projects.contains(project.id) == true, !project.environments.isEmpty { Button("Add Secret", systemImage: "plus") { adding = true } } }
        .sheet(isPresented: $adding) { SecretForm(model: model, project: project) }
        .navigationTitle(project.name)
    }
}

struct SecretView: View {
    @ObservedObject var model: PhoneModel
    let secret: Secret
    @State private var editing: Opened?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            SecretSection(model: model, what: "value", title: secret.name, ready: secret.ready) { try open($0) }
            if secret.twoVersions { Section { Text("There are two values for this secret. \(model.edits == nil ? "Choose which one to keep on a Mac." : "To keep only this one, tap Edit and Save.")") } }
            if model.edits != nil {
                ChangeButtons(model: model, id: secret.id, title: secret.name, ready: secret.ready) {
                    var value = ""
                    model.approve("edit \(secret.name)") { value = try open($0) } done: { if $0 { editing = Opened(value: value) } }
                }
            }
            Problem(model: model)
        }
        .navigationTitle(secret.name).navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { opened in if let project = model.projects.first(where: { $0.id == secret.project }) { SecretForm(model: model, project: project, old: secret, value: opened.value) } }
        // A changed secret is a new one, also when the Mac changed it.
        .onChange(of: model.vault?.secrets(project: secret.project).contains { $0.id == secret.id }) { _, here in if here != true { dismiss() } }
    }
    private func open(_ context: LAContext) throws -> String { try model.vault?.openSecrets(ids: [secret.id], context: context)[secret.name] ?? "" }
}

// MARK: Changing things

/// A value that was opened with Face ID to be edited.
struct Opened: Identifiable { let id = UUID(); let value: String }

struct WaitingMark: View {
    var body: some View { Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary).accessibilityLabel("Waiting for your Mac") }
}

/// This iPhone doesn't know who else has something, so it can only say this in general.
struct OthersNote: View {
    var body: some View { Text("If your Mac also shares this with someone else, they can't open what you save here until you approve it on your Mac, under Devices.") }
}

struct ChangesSection: View {
    @ObservedObject var model: PhoneModel
    var body: some View {
        let waiting = model.changes.filter { $0.refusal == nil }, refused = model.changes.filter { $0.refusal != nil }
        if !waiting.isEmpty {
            Section {
                ForEach(waiting) { change in Label(change.title, systemImage: change.deletes ? "trash" : "square.and.pencil") }
            } header: { Text("Waiting for your Mac") } footer: { Text("Your Mac takes these when PassRat is open there.") }
        }
        if !refused.isEmpty {
            Section("Not saved") {
                ForEach(refused) { change in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(change.title).font(.headline)
                        Text(change.refusal?.words ?? "").foregroundStyle(.secondary)
                        Button("Dismiss") { model.dismiss(change) }.buttonStyle(.borderless)
                    }
                }
            }
        }
    }
}

struct ChangeButtons: View {
    @ObservedObject var model: PhoneModel
    let id, title: String
    let ready: Bool
    let edit: () -> Void
    @State private var deleting = false

    var body: some View {
        Section {
            if ready { Button("Edit", action: edit) }
            Button("Delete", role: .destructive) { deleting = true }
        }
        .confirmationDialog("Delete \(title)?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete Everywhere", role: .destructive) { model.change("delete \(title), also on your Mac") { [id] in try $0.sendDelete(id: id) } }
        } message: { Text("It is deleted on your Mac too, and on every device it is shared with. This can't be undone.") }
    }
}

struct LoginForm: View {
    @ObservedObject var model: PhoneModel
    var old: Login?
    @State var password = ""
    @State private var site = ""
    @State private var username = ""
    @State private var named = false
    @Environment(\.dismiss) private var dismiss

    /// A login that is shared by itself keeps its site and username, because those are what is shared.
    private var fixed: Bool { model.edits?.logins != true }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Kind", selection: $named) { Text("Website").tag(false); Text("Something else").tag(true) }.pickerStyle(.segmented).disabled(fixed)
                    TextField(named ? "Name, such as Home Wi-Fi" : "Website, such as example.com", text: $site).keyboardType(named ? .default : .URL)
                        .textInputAutocapitalization(named ? .sentences : .never).disabled(fixed).foregroundStyle(fixed ? .secondary : .primary)
                    TextField("Username or email", text: $username).textInputAutocapitalization(.never).keyboardType(.emailAddress).disabled(fixed).foregroundStyle(fixed ? .secondary : .primary)
                    TextField("Password", text: $password).font(.body.monospaced()).textInputAutocapitalization(.never).privacySensitive()
                } footer: { OthersNote() }.autocorrectionDisabled()
                Problem(model: model)
            }
            .navigationTitle(old == nil ? "New Login" : "Edit Login").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let place = named ? "name:" + site.trimmingCharacters(in: .whitespaces) : site
                        model.change("save this login") { [username, password, old] in try $0.sendLogin(site: place, username: username, password: password, replacing: old?.id) } done: { dismiss() }
                    }.disabled(site.isEmpty || password.isEmpty)
                }
            }
        }
        .modifier(Covered())
        .onAppear { model.note = ""; if let old { site = old.title; username = old.username; named = !old.hasSite } }
    }
}

struct SecretForm: View {
    @ObservedObject var model: PhoneModel
    let project: Project
    var old: Secret?
    @State var value = ""
    @State private var name = ""
    @State private var environment = ""
    @Environment(\.dismiss) private var dismiss

    /// One secret that is shared by itself keeps its name, because that name is what is shared.
    private var fixed: Bool { model.edits?.projects.contains(project.id) != true }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Environment", selection: $environment) { ForEach(project.environments, id: \.self) { Text($0).tag($0) } }.disabled(fixed)
                    TextField("Name, such as API_KEY", text: $name).font(.body.monospaced()).disabled(fixed).foregroundStyle(fixed ? .secondary : .primary)
                    TextField("Value", text: $value, axis: .vertical).font(.body.monospaced()).lineLimit(1...8).privacySensitive()
                } footer: { OthersNote() }.textInputAutocapitalization(.never).autocorrectionDisabled()
                Problem(model: model)
            }
            .navigationTitle(old == nil ? "New Secret" : "Edit Secret").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        model.change("save this secret") { [name, value, project, environment, old] in try $0.sendSecret(name: name, value: value, project: project.id, environment: environment, replacing: old?.id) } done: { dismiss() }
                    }.disabled(name.isEmpty || value.isEmpty || environment.isEmpty)
                }
            }
        }
        .modifier(Covered())
        .onAppear { model.note = ""; name = old?.name ?? ""; environment = old?.environment ?? project.environments.first ?? "" }
    }
}
