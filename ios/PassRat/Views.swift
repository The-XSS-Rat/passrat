import LocalAuthentication
import SwiftUI

struct RootView: View {
    @ObservedObject var model: PhoneModel
    private enum Tab { case logins, projects, sync }
    @State private var tab: Tab?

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
        } else if !model.state.isOn {
            NavigationStack { ConnectView(model: model) }
        } else {
            // Until a Mac shares the vault there is nothing else to do.
            TabView(selection: Binding(get: { tab ?? (model.state.sharedWith.isEmpty && model.logins.isEmpty ? .sync : .logins) }, set: { tab = $0 })) {
                NavigationStack { LoginsView(model: model) }.tabItem { Label("Logins", systemImage: "key") }.tag(Tab.logins)
                NavigationStack { ProjectsView(model: model) }.tabItem { Label("Projects", systemImage: "folder") }.tag(Tab.projects)
                NavigationStack { SyncView(model: model) }.tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                    .badge(model.state.found.count).tag(Tab.sync)
            }
        }
    }
}

struct Problem: View {
    @ObservedObject var model: PhoneModel
    var body: some View { if !model.note.isEmpty { Section { Text(model.note).foregroundStyle(.red) } } }
}

// MARK: First use

struct ConnectView: View {
    @ObservedObject var model: PhoneModel
    @State private var address = ""
    @State private var bucket = ""
    @State private var id = ""
    @State private var secret = ""

    private var place: R2Place? {
        #if DEBUG && targetEnvironment(simulator)
        // Tests use a stand-in for R2 on the Mac. A build for a real iPhone doesn't have this.
        if let port = ProcessInfo.processInfo.environment["PASSRAT_TEST_PORT"] { return R2Place(endpoint: URL(string: "http://127.0.0.1:\(port)")!, bucket: "passrat") }
        #endif
        return R2Place(address: address, bucket: bucket)
    }

    var body: some View {
        Form {
            Section {
                Text("Use the vault from your Macs on this iPhone. It has to be in your R2 bucket. You approve this iPhone on each Mac.")
            }
            Section {
                Text("1. In Cloudflare, open R2, then Manage next to API Tokens.")
                Text("2. Create a token for this iPhone with Object Read & Write, for the bucket of your vault only.")
                Text("3. Copy the values into the fields below. Text you copy on your Mac can be pasted here.")
                Link("Open Cloudflare R2", destination: URL(string: "https://dash.cloudflare.com/?to=/:account/r2/overview")!)
            } header: { Text("Make a key for this iPhone") } footer: { Text("A key of its own means you can cut off only this iPhone if you lose it.") }
            Section {
                TextField("S3 API address", text: $address).keyboardType(.URL)
                TextField("Bucket, if not in the address", text: $bucket)
                TextField("Access Key ID", text: $id)
                SecureField("Secret Access Key", text: $secret).textContentType(.oneTimeCode)
            } header: { Text("Your bucket") } footer: {
                if !address.isEmpty && place == nil { Text(StoreProblem.badAddress.localizedDescription) }
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            Problem(model: model)
            Section {
                Button {
                    // An empty field when the page closes, or iOS offers to save the key in its own passwords.
                    let typed = secret
                    secret = ""
                    if let place { model.connect(place, R2Key(id: id, secret: typed)) { if !$0 { secret = typed } } }
                } label: { HStack { Text("Connect"); if model.busy { Spacer(); ProgressView() } } }
                    .disabled(place == nil || id.isEmpty || secret.isEmpty || model.busy)
            }
        }
        .navigationTitle("PassRat")
    }
}

// MARK: Sync

struct SyncView: View {
    @ObservedObject var model: PhoneModel
    @State private var erasing = false

    var body: some View {
        Form {
            Section {
                ForEach(model.state.sharedWith) { mac in Label("Shared with \(mac.name)", systemImage: "checkmark.circle.fill") }
                ForEach(model.state.found) { found in
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Found a Mac").font(.headline)
                        Text(found.number).font(.largeTitle.monospacedDigit().bold())
                        Text("Allow it only if your own Mac shows this number.").foregroundStyle(.secondary)
                        Button("Allow…") { model.allow(found) }.buttonStyle(.borderedProminent).disabled(model.busy)
                    }
                }
                if model.state.found.isEmpty {
                    if !model.state.waitingFor.isEmpty { Label("Waiting for your Mac. Approve this iPhone there.", systemImage: "hourglass") }
                    else if model.state.looking {
                        HStack(spacing: 12) { ProgressView(); Text("Looking for your Mac. On the Mac, open PassRat, then Storage, and click Add Another Mac or Look Again.") }
                    } else if model.state.sharedWith.isEmpty { Text("No Mac yet.") }
                }
                if !model.state.looking { Button("Add a Mac") { model.lookAgain() }.disabled(model.busy) }
            } header: { Text("Your Macs") } footer: { Text("Approve this iPhone on each Mac you save logins on. Keep PassRat open on both while they find each other.") }
            if let problem = model.state.problem { Section { Text(problem.replacingOccurrences(of: "this Mac", with: "this iPhone")).foregroundStyle(.red) } }
            Problem(model: model)
            Section {
                Button("Erase From This iPhone", role: .destructive) { erasing = true }.disabled(model.busy)
            } footer: { Text("Your Macs keep everything. If you lose this iPhone, delete its key in Cloudflare and change your passwords.") }
        }
        .navigationTitle("Sync")
        .confirmationDialog("Erase the vault on this iPhone?", isPresented: $erasing, titleVisibility: .visible) {
            Button("Erase", role: .destructive) { model.erase() }
        } message: { Text("Something you saved here that hasn't reached a Mac yet is lost.") }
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
                    VStack(alignment: .leading) {
                        Text(login.title.replacingOccurrences(of: "https://", with: "")).font(.headline)
                        Text(login.username).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .overlay {
            if model.logins.isEmpty {
                ContentUnavailableView("No logins yet", systemImage: "key", description: Text(model.state.sharedWith.isEmpty ? "Open Sync to connect your Mac." : "Add one with the plus button."))
            } else if shown.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search)
        .refreshable { model.sync() }
        .navigationTitle("Logins")
        .toolbar { Button("Add Login", systemImage: "plus") { adding = true } }
        .sheet(isPresented: $adding) { NavigationStack { AddLoginView(model: model) } }
    }
}

struct LoginView: View {
    @ObservedObject var model: PhoneModel
    let login: Login
    @Environment(\.dismiss) private var dismiss
    @State private var deleting = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Username", value: login.username)
                Button("Copy Username") { PhoneModel.copy(login.username) }
            }
            SecretSection(model: model, what: "password", title: login.title, ready: login.ready) { try model.vault?.openPassword(id: login.id, context: $0).password ?? "" }
            if let version = login.version { Section { Text("There are two passwords for this login. This one was \(version). Choose which one to keep on a Mac.") } }
            if login.hasSite, let url = URL(string: login.site) { Section { Link("Open \(login.title)", destination: url) } }
            Problem(model: model)
            Section { Button("Delete Login", role: .destructive) { deleting = true } }
        }
        .navigationTitle(login.title.replacingOccurrences(of: "https://", with: ""))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete this login on all your devices?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.delete(login) }
        }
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
            } else { Text("A Mac that has this \(what) still has to approve this iPhone. Open Sync and choose Add a Mac.") }
        } footer: { if ready { Text("A copied \(what) is cleared after 45 seconds. Until then other apps can paste it.") } }
        .task(id: shown) { if shown != nil { try? await Task.sleep(for: .seconds(30)); if !Task.isCancelled { shown = nil } } }
        .task(id: copied) { if copied { try? await Task.sleep(for: .seconds(3)); copied = false } }
    }
}

struct AddLoginView: View {
    @ObservedObject var model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var noSite = false
    @State private var site = ""
    @State private var username = ""
    @State private var password = ""

    private var place: String? { noSite ? Origin.named(site) : Origin.normalize(site) }

    var body: some View {
        Form {
            Section {
                Toggle("Not for a website", isOn: $noSite)
                TextField(noSite ? "Name, such as Home Wi-Fi" : "Website", text: $site).keyboardType(noSite ? .default : .URL)
                TextField("Username", text: $username)
                SecureField("Password", text: $password).textContentType(.oneTimeCode)
            } footer: { Text("The same website and username replaces the old password on all your devices.") }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            Problem(model: model)
        }
        .navigationTitle("Add Login").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard let place, model.save(site: place, username: username, password: password) else { return }
                    // As in ConnectView, empty before the page closes.
                    password = ""
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { dismiss() }
                }.disabled(place == nil || password.isEmpty)
            }
        }
    }
}

// MARK: Projects

struct ProjectsView: View {
    @ObservedObject var model: PhoneModel
    var body: some View {
        List(model.projects) { project in NavigationLink(project.name) { ProjectView(model: model, project: project) } }
            .overlay { if model.projects.isEmpty { ContentUnavailableView("No projects", systemImage: "folder", description: Text("Projects from your Macs show up here.")) } }
            .navigationTitle("Projects")
    }
}

struct ProjectView: View {
    @ObservedObject var model: PhoneModel
    let project: Project

    var body: some View {
        List {
            ForEach(project.environments, id: \.self) { environment in
                let secrets = model.vault?.secrets(project: project.id, environment: environment) ?? []
                if !secrets.isEmpty {
                    Section(environment) {
                        ForEach(secrets) { secret in
                            NavigationLink(secret.name) {
                                Form {
                                    SecretSection(model: model, what: "value", title: secret.name, ready: secret.ready) { try model.vault?.openSecrets(ids: [secret.id], context: $0)[secret.name] ?? "" }
                                    if secret.twoVersions { Section { Text("There are two values for this secret. Choose which one to keep on a Mac.") } }
                                    Problem(model: model)
                                }.navigationTitle(secret.name).navigationBarTitleDisplayMode(.inline)
                            }
                        }
                    }
                }
            }
        }
        .overlay { if model.vault?.secrets(project: project.id).isEmpty != false { ContentUnavailableView("No secrets", systemImage: "key") } }
        .navigationTitle(project.name)
    }
}
