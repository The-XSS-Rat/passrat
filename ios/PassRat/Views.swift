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
                NavigationStack { ProjectsView(model: model) }.tabItem { Label("Projects", systemImage: "folder") }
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
            } footer: { Text("Your Mac decides what is on this iPhone. Change it there, under Devices. PassRat must be open on the Mac to send changes.") }
            SyncProblem(model: model)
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
                ContentUnavailableView("No logins yet", systemImage: "key", description: Text("Share logins with this iPhone on your Mac, under Devices."))
            } else if shown.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search)
        .refreshable { model.sync() }
        .navigationTitle("Logins")
    }
}

struct LoginView: View {
    @ObservedObject var model: PhoneModel
    let login: Login
    @Environment(\.dismiss) private var dismiss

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
        }
        .navigationTitle(login.title.replacingOccurrences(of: "https://", with: ""))
        .navigationBarTitleDisplayMode(.inline)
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
