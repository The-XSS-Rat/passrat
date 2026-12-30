import LocalAuthentication
import PassRatCore
import SwiftUI

enum Section: String, CaseIterable, Identifiable {
    case logins = "Logins", codes = "Sign-in codes", registration = "Registration information", projects = "Projects", github = "GitHub", agents = "Agents", links = "Links", people = "Devices", importing = "Import", activity = "Activity", storage = "Storage", setup = "Setup"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .logins: return "person.badge.key"
        case .codes: return "lock.badge.clock"
        case .registration: return "person.text.rectangle"
        case .projects: return "folder"
        case .github: return "arrow.triangle.2.circlepath"
        case .agents: return "cpu"
        case .links: return "link"
        case .people: return "laptopcomputer.and.iphone"
        case .importing: return "square.and.arrow.down"
        case .activity: return "clock"
        case .storage: return "externaldrive.badge.icloud"
        case .setup: return "gearshape"
        }
    }
}

/// What the main window shows. It never holds a password or a value.
final class AppModel: ObservableObject {
    @Published var section: Section? = .logins
    @Published var project: String?
    @Published private(set) var logins: [Login] = []
    @Published private(set) var projects: [Project] = []
    @Published private(set) var agents: [Agent] = []
    @Published private(set) var people: [Person] = []
    @Published private(set) var passkeys: [Passkey] = []
    @Published private(set) var codes: [CodeAccount] = []
    @Published private(set) var activity: [Activity] = []
    @Published private(set) var allowed: [Allowances.Item] = []
    @Published var access: AccessAsk?
    @Published var link: LinkAsk?
    @Published private(set) var links: [ClaudeLink] = []
    @Published var note = ""
    /// Files were read for an import that isn't done yet.
    var hasUnsaved = false

    let service: Service
    var vault: Vault { service.vault }
    let github: GitHubModel
    var addLogin: () -> Void = {}
    var addCodes: () -> Void = {}
    var newSerial: () -> Void = {}
    var newPhone: () -> Void = {}
    var sendOnce: (LinkSource) -> Void = { _ in }
    var addSecret: (_ project: String, _ environment: String, _ name: String) -> Void = { _, _, _ in }
    /// Shows a value in its own window, which stays out of screenshots.
    var reveal: (_ title: String, _ value: String) -> Void = { _, _ in }

    init(_ service: Service, github: GitHubModel) {
        self.service = service; self.github = github
        let later = { [weak self] in DispatchQueue.main.async { self?.reload() } }
        service.book.changed = { [weak self] in
            guard let self else { return }
            let agents = service.book.agents
            service.allowances.drop { key, _ in agents.first { $0.id == key.agent }?.grants[key.project]?.contains(key.environment) != true }
            later()
        }
        service.log.changed = { later() }
        service.allowances.changed = { later() }
        reload()
    }

    func reload() {
        logins = vault.list(); passkeys = vault.passkeys; codes = vault.codes; projects = vault.projects; people = vault.people; agents = service.book.agents; links = service.book.links; activity = service.log.all.reversed(); allowed = service.allowances.all
        if project == nil || !projects.contains(where: { $0.id == project }) { project = projects.first?.id }
    }

    /// Runs something that can fail and shows why.
    func attempt(_ work: () throws -> Void) {
        note = ""
        do { try work() } catch { note = error.localizedDescription }
        reload()
    }

    func approve(_ reason: String, _ work: @escaping (LAContext) throws -> Void) {
        note = ""
        withApproval(reason, work) { [weak self] in self?.note = $0 ?? ""; self?.reload() }
    }

    private func open(_ reason: String, _ read: @escaping (LAContext) throws -> String, _ use: @escaping (String) -> Void) {
        var value = ""
        note = ""
        // What the person looks at themselves asks once in 24 hours.
        DispatchQueue.global().async { [weak self, unlock = service.unlock] in
            var problem: String?
            do { value = try unlock.with(reason) { try read($0) } } catch PassRatError.notApproved { problem = "Not approved." } catch { problem = (error as? PassRatError)?.localizedDescription ?? "That did not work." }
            DispatchQueue.main.async { if let problem { self?.note = problem } else { use(value) } }
        }
    }

    func show(_ title: String, _ read: @escaping (LAContext) throws -> String) { open("show \(title)", read) { [weak self] in self?.reveal(title, $0) } }

    func copy(_ title: String, _ read: @escaping (LAContext) throws -> String) {
        open("copy \(title)", read) { [weak self] value in
            let board = NSPasteboard.general
            // This Mac only, so it doesn't go to other devices. Clipboard managers that respect the mark skip it.
            board.prepareForNewContents(with: .currentHostOnly)
            board.setString(value, forType: .string)
            board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            let mark = board.changeCount
            self?.note = "Copied for 45 seconds. Until then other programs on this Mac can read it, including commands Claude runs."
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) {
                if board.changeCount == mark { board.clearContents() }
                if self?.note.hasPrefix("Copied") == true { self?.note = "" }
            }
        }
    }
}

struct MainView: View {
    @ObservedObject var model: AppModel
    let share: ShareModel
    let join: JoinModel
    let setup: SetupModel
    let allowFilling: () -> Void

    var body: some View {
        NavigationSplitView {
            List(Section.allCases, selection: $model.section) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
                .navigationSplitViewColumnWidth(200)
        } detail: {
            VStack(spacing: 0) {
                Group {
                    switch model.section ?? .logins {
                    case .logins: LoginsView(model: model)
                    case .codes: CodesView(model: model)
                    case .registration: RegistrationView(service: model.service)
                    case .projects: ProjectsView(model: model)
                    case .github: GitHubView(model: model.github, app: model)
                    case .agents: AgentsView(model: model)
                    case .links: LinksView(model: share, app: model)
                    case .people: PeopleView(model: share, join: join, app: model)
                    case .importing: ImportView(model: model)
                    case .activity: ActivityView(model: model)
                    case .storage: StorageView(model: share, app: model)
                    case .setup: ScrollView { SetupView(model: share, setup: setup, allowFilling: allowFilling, share: { model.section = .storage }).frame(maxWidth: .infinity, alignment: .leading) }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                if !model.note.isEmpty {
                    Divider()
                    HStack { Text(model.note).lineLimit(3); Spacer(); Button("OK") { model.note = "" } }.padding(12)
                }
            }
            .navigationTitle(model.section?.rawValue ?? "PassRat")
        }
        .frame(minWidth: 780, minHeight: 480)
        .onReceive(NotificationCenter.default.publisher(for: .vaultChanged)) { _ in model.reload() }
        .onChange(of: model.section) { model.note = "" }
    }
}

extension View {
    /// Wide enough for a password or key of 64 characters on one line, and wider when the person drags the edge.
    /// The ideal width keeps long text from opening a window as wide as that text on one line.
    func roomy() -> some View { frame(minWidth: 720, idealWidth: 720, maxWidth: .infinity) }
}

/// Where the main window starts: roomy, but never larger than the display.
func startSize(in area: NSSize) -> NSSize { NSSize(width: min(1100, area.width), height: min(720, area.height)) }

/// A window around `view`. Without `size` it is as large as the view asks for.
func makeWindow(_ view: some View, size: NSSize? = nil) -> NSWindow {
    let window = NSWindow(contentViewController: NSHostingController(rootView: view))
    if let size { window.setContentSize(size) }
    return window
}

/// Text that wraps. Without a smallest width, a window asks how high it is at almost no width, and a page with it gets far too high.
func words(_ text: String) -> some View { Text(text).fixedSize(horizontal: false, vertical: true).frame(minWidth: 240, alignment: .leading) }

/// For what this Mac got through a serial key.
var fromElsewhere: some View { Text("Shared by another device. Change it there.").font(.caption).foregroundStyle(.secondary) }

struct Empty: View {
    let title, text, icon: String
    var body: some View { ContentUnavailableView(title, systemImage: icon, description: Text(text)) }
}

struct GenerateButton: View {
    let use: (String) -> Void
    @State private var made = false
    var body: some View {
        HStack {
            Button("Generate") { use(Self.make()); made = true }
            if made { Text("24 random characters are filled in.").font(.caption).foregroundStyle(.secondary) }
        }
    }

    /// Letters and digits without look-alikes, plus a few signs that most sites accept.
    static func make(_ length: Int = 24) -> String {
        let groups = ["ABCDEFGHJKLMNPQRSTUVWXYZ", "abcdefghijkmnopqrstuvwxyz", "23456789", "-_.!"].map(Array.init), all = groups.flatMap { $0 }
        while true {
            let made = (0..<length).map { _ in all.randomElement()! }
            if groups.allSatisfy({ group in made.contains(where: group.contains) }) { return String(made) }
        }
    }
}

// MARK: Logins

struct LoginsView: View {
    @ObservedObject var model: AppModel
    @State private var search = ""
    @State private var doomed: Login?
    @State private var doomedKey: Passkey?

    private var keys: [Passkey] { search.isEmpty ? model.passkeys : model.passkeys.filter { "\($0.site) \($0.username)".localizedCaseInsensitiveContains(search) } }
    private var shown: [Login] { search.isEmpty ? model.logins : model.logins.filter { "\($0.title) \($0.username)".localizedCaseInsensitiveContains(search) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                Spacer()
                Button("Add Login…", action: model.addLogin)
            }.padding(12)
            if model.logins.isEmpty && model.passkeys.isEmpty { Empty(title: "No logins yet", text: "Add one, or import a CSV file.", icon: "person.badge.key") } else {
                List {
                    ForEach(keys) { key in
                        HStack {
                            VStack(alignment: .leading) {
                                Label(key.site, systemImage: "person.badge.key.fill")
                                Text("\(key.username.isEmpty ? "No username" : key.username), passkey").foregroundStyle(.secondary)
                                if !key.ready { Text("Waiting for approval on your other Mac.").font(.caption).foregroundStyle(.orange) }
                            }
                            Spacer()
                            Button("Delete…") { doomedKey = key }
                        }.padding(.vertical, 2)
                    }
                    ForEach(shown) { login in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(login.title)
                            Text([login.username.isEmpty ? "No username" : login.username, login.hasSite ? nil : "no website"].compactMap { $0 }.joined(separator: ", ")).foregroundStyle(.secondary)
                            if let version = login.version { Text("Two passwords exist. This one was \(version).").font(.caption).foregroundStyle(.orange) }
                            if !login.ready { Text("Waiting for approval on your other Mac.").font(.caption).foregroundStyle(.orange) }
                            if login.received { fromElsewhere }
                        }
                        Spacer()
                        if login.ready {
                            Button("Copy…") { model.copy(title(login)) { try model.vault.openPassword(id: login.id, context: $0).password } }
                            Button("Show…") { model.show(title(login)) { try model.vault.openPassword(id: login.id, context: $0).password } }
                            if login.version != nil && !login.received { Button("Keep This One…") { model.approve("keep \(title(login)) and drop the other one") { try model.vault.keep(id: login.id, context: $0) } } }
                        }
                        if !login.received { Button("Delete…") { doomed = login } }
                    }.padding(.vertical, 2)
                    }
                }
            }
        }
        .alert("Delete this passkey?", isPresented: Binding(get: { doomedKey != nil }, set: { if !$0 { doomedKey = nil } }), presenting: doomedKey) { key in
            Button("Delete", role: .destructive) { model.attempt { try model.vault.deletePasskey(id: key.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\($0.username.isEmpty ? "" : "\($0.username), ")\($0.site), on all your Macs. First make sure you can sign in there another way. This can't be undone.") }
        .alert("Delete this login?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed) { login in
            Button("Delete", role: .destructive) { model.attempt { try model.vault.delete(id: login.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\($0.username.isEmpty ? "" : "\($0.username), ")\($0.title), on all your Macs. This can't be undone.") }
    }

    private func title(_ login: Login) -> String { "the password\(login.username.isEmpty ? "" : " of \(login.username)") \(login.hasSite ? "on" : "for") \(login.title)" }
}

// MARK: Projects

struct ProjectsView: View {
    @ObservedObject var model: AppModel
    @State private var editing: Project?
    @State private var adding = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(model.projects, selection: $model.project) { project in Label(project.name, systemImage: project.received ? "folder.badge.person.crop" : "folder").tag(project.id) }
                Button("New Project…") { adding = true }.padding(10)
            }.frame(width: 180)
            Divider()
            if let project = model.projects.first(where: { $0.id == model.project }) {
                ProjectView(model: model, project: project, edit: { editing = project }).id(project.id)
            } else { Empty(title: "No projects yet", text: "A project keeps API keys and other secrets together, apart for dev, staging and prod.", icon: "folder") }
        }
        .sheet(isPresented: $adding) { ProjectForm(model: model, project: nil) }
        .sheet(item: $editing) { ProjectForm(model: model, project: $0) }
    }
}

struct ProjectForm: View {
    @ObservedObject var model: AppModel
    let project: Project?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var environments: String
    @State private var problem = ""

    init(model: AppModel, project: Project?) {
        self.model = model; self.project = project
        _name = State(initialValue: project?.name ?? "")
        _environments = State(initialValue: (project?.environments ?? Project.usualEnvironments).joined(separator: ", "))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(project == nil ? "New project" : "Edit project").font(.headline)
            Form {
                TextField("Name", text: $name)
                TextField("Environments", text: $environments)
            }
            if !problem.isEmpty { words(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }.padding(20).roomy()
    }

    private func save() {
        let list = environments.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        do {
            if let project {
                if let used = model.vault.secrets(project: project.id).first(where: { !list.contains($0.environment) }) {
                    problem = "\(used.environment) still has secrets. Delete those first."
                    return
                }
                try model.vault.editProject(id: project.id, name: name, environments: list)
            } else { model.project = try model.vault.addProject(name: name, environments: list).id }
            model.reload()
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}

struct ProjectView: View {
    @ObservedObject var model: AppModel
    let project: Project
    let edit: () -> Void
    @State var environment = ""
    @State private var search = ""
    @State private var doomed: Secret?
    @State private var deleting = false
    @State private var picking = false
    @State private var syncing = false
    @State var showFiles = false

    private var current: String { project.environments.contains(environment) ? environment : project.environments.first ?? "" }

    var body: some View {
        let all = model.vault.secrets(project: project.id, environment: current), empty = model.vault.wanted(project: project.id).filter { $0.environment == current }
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(project.name).font(.title2.bold())
                    Spacer()
                    if project.received { fromElsewhere } else {
                        Button("Edit…", action: edit)
                        Button("Delete…") { deleting = true }
                    }
                }
                Picker("Show", selection: $showFiles) { Text("Secrets").tag(false); Text("Files (\(model.vault.files(project: project.id).count))").tag(true) }.pickerStyle(.segmented).labelsHidden().fixedSize()
                if !showFiles { HStack {
                    Picker("Environment", selection: Binding(get: { current }, set: { environment = $0 })) { ForEach(project.environments, id: \.self) { Text($0) } }.fixedSize()
                    TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 180)
                    Spacer()
                    if !project.received {
                        Button("Sync to GitHub…") { syncing = true }.disabled(all.isEmpty)
                        Button("From Logins…") { picking = true }.disabled(model.logins.isEmpty || current.isEmpty)
                        Button("Add Secret…") { model.addSecret(project.id, current, "") }
                    }
                } }
            }.padding(12)
            if showFiles { FilesView(model: model, project: project) } else if all.isEmpty && empty.isEmpty { Empty(title: "No secrets in \(current)", text: project.received ? "Nothing here is shared with this Mac." : "Add one, pick from your logins, or import a file.", icon: "key") } else {
                List {
                    ForEach(empty.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { EmptyRow(app: model, item: $0).padding(.vertical, 2) }
                    ForEach(all.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { secret in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(secret.name).font(.body.monospaced())
                            Text("Saved \(secret.savedAt.formatted(.relative(presentation: .named)))\(old(secret) ? ". Older than 90 days." : "")").font(.caption).foregroundStyle(old(secret) ? .orange : .secondary)
                            if secret.twoVersions { Text("Two values exist. This one was saved on \(secret.savedOn).").font(.caption).foregroundStyle(.orange) }
                            if !secret.ready { Text("Waiting for approval on your other Mac.").font(.caption).foregroundStyle(.orange) }
                            if secret.exposed { Text("Someone who lost access could read this value. Replace it.").font(.caption).foregroundStyle(.orange) }
                        }
                        Spacer()
                        if secret.ready {
                            Button("Copy…") { model.copy(title(secret)) { try open(secret, $0) } }
                            Button("Show…") { model.show(title(secret)) { try open(secret, $0) } }
                            Button("Send Once…") { model.sendOnce(.value(title: title(secret)) { try open(secret, $0) }) }
                            if secret.twoVersions && !secret.received { Button("Keep This One…") { model.approve("keep \(title(secret)) and drop the other one") { try model.vault.keepSecret(id: secret.id, context: $0) } } }
                        }
                        if !secret.received {
                            Button("Replace…") { model.addSecret(project.id, current, secret.name) }
                            Button("Delete…") { doomed = secret }
                        }
                    }.padding(.vertical, 2)
                    }
                }
            }
        }
        .sheet(isPresented: $syncing) { GitHubPushView(model: model.github, project: project, environment: current, openGitHub: { model.section = .github }, close: { syncing = false }) }
        .sheet(isPresented: $picking) { PickView(model: model, project: project, environment: current) { picking = false } }
        .alert("Delete this secret?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed) { secret in
            Button("Delete", role: .destructive) { model.attempt { try model.vault.deleteSecret(id: secret.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\($0.name) in \(project.name), \($0.environment), on all your Macs. This can't be undone.") }
        .alert("Delete \(project.name)?", isPresented: $deleting) {
            Button("Delete Project", role: .destructive) { model.attempt { try model.vault.deleteProject(id: project.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("All \(model.vault.secrets(project: project.id).count) secrets and \(model.vault.files(project: project.id).count) files in it are deleted on all your Macs. This can't be undone.") }
    }

    private func old(_ secret: Secret) -> Bool { secret.savedAt < Date().addingTimeInterval(-90 * 86400) }
    private func title(_ secret: Secret) -> String { "\(secret.name) from \(project.name), \(secret.environment)" }
    private func open(_ secret: Secret, _ context: LAContext) throws -> String {
        guard let value = try model.vault.openSecrets(ids: [secret.id], context: context)[secret.name] else { throw PassRatError.secretNotFound }
        return value
    }
}

struct SecretView: View {
    let vault: Vault
    /// Set when an agent asked for this secret.
    let agent: String?
    let close: () -> Void
    @State var project: String
    @State var environment: String
    @State var name: String
    @State private var value = ""
    @State private var long = false
    @State private var problem = ""

    var body: some View {
        let current = vault.project(id: project)
        VStack(alignment: .leading, spacing: 12) {
            if let agent { words("\(agent) asked for this secret. It will be able to use it, but not see it.").font(.callout) }
            Form {
                if agent == nil {
                    Picker("Project", selection: $project) { ForEach(vault.projects.filter { !$0.received }) { Text($0.name).tag($0.id) } }
                    Picker("Environment", selection: $environment) { ForEach(current?.environments ?? [], id: \.self) { Text($0) } }
                } else {
                    LabeledContent("Project", value: current?.name ?? "")
                    LabeledContent("Environment", value: environment)
                }
                TextField("Name", text: $name, prompt: Text("STRIPE_API_KEY"))
                if long { TextEditor(text: $value).font(.body.monospaced()).frame(height: 120) } else { SecureField("Value", text: $value) }
                Toggle("Several lines, such as a certificate", isOn: $long)
                if !long { GenerateButton { value = $0 } }
            }
            if vault.secrets(project: project, environment: environment).contains(where: { $0.name == name }) { Text("This replaces the value you saved before.").foregroundStyle(.orange) }
            if !problem.isEmpty { words(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(name.isEmpty || value.isEmpty)
            }
        }
        .padding(20).roomy()
        .onChange(of: project) { if vault.project(id: project)?.environments.contains(environment) != true { environment = vault.project(id: project)?.environments.first ?? "" } }
    }

    private func save() {
        do {
            try vault.saveSecrets([.init(name: name.trimmingCharacters(in: .whitespaces), value: value)], project: project, environment: environment)
            value = ""
            close()
        } catch { problem = error.localizedDescription }
    }
}

/// One value, in a window that stays out of screenshots and closes by itself.
struct RevealView: View {
    let title, value: String
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title.prefix(1).uppercased() + title.dropFirst()).font(.headline)
            ScrollView { Text(value).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 200)
            HStack { Text("Closes after 30 seconds.").foregroundStyle(.secondary); Spacer(); Button("Close", action: close).keyboardShortcut(.defaultAction) }
        }
        .padding(20).roomy()
        .task { try? await Task.sleep(for: .seconds(30)); if !Task.isCancelled { close() } }
    }
}

struct ActivityView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("What agents did on this Mac. Only names and commands are kept, never values.").foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { model.service.log.clear() }.disabled(model.activity.isEmpty)
            }.padding(12)
            if model.activity.isEmpty { Empty(title: "Nothing yet", text: "Fills and commands show up here.", icon: "clock") } else {
                List(model.activity) { item in
                    HStack(alignment: .top) {
                        Image(systemName: item.ok ? "checkmark.circle" : "xmark.circle").foregroundStyle(item.ok ? .green : .orange)
                        VStack(alignment: .leading) {
                            Text(item.what).lineLimit(3).textSelection(.enabled)
                            Text(([item.agent] + [item.project, item.environment].compactMap { $0 } + [item.at.formatted(date: .abbreviated, time: .shortened)]).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}
