import PassRatCore
import SwiftUI

/// Connecting to GitHub, and the names it has that have no value here.
struct GitHubView: View {
    @ObservedObject var model: GitHubModel
    @ObservedObject var app: AppModel
    @State private var token = ""
    @State private var leaving = false
    @State private var showProblems = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if model.connected { connected } else { connect }
                if !model.note.isEmpty { words(model.note) }
                if model.connected {
                    empty
                    if let look = model.look { found(look) }
                }
            }.padding(16).frame(maxWidth: 680, alignment: .leading)
        }
        .alert("Disconnect from GitHub?", isPresented: $leaving) {
            Button("Disconnect", role: .destructive) { model.disconnect() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("PassRat deletes the token from this Mac. Your secrets stay, here and on GitHub.") }
    }

    private var connect: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                words("PassRat can send an environment's secrets to a repo, and look which secrets your repos have that are still missing here. GitHub only tells the names of secrets, never their values.")
                words("1. Make a token on GitHub. The page opens with the right permissions filled in: Secrets and Environments, read and write, and Actions, read.")
                words("2. Under Repository access there, choose the repos PassRat may use.")
                words("3. Paste the token here, never in a chat. It stays in this Mac's Keychain.")
                Link("Make a Token on GitHub", destination: GitHub.newToken)
                HStack {
                    SecureField("Token", text: $token).textFieldStyle(.roundedBorder)
                    if model.busy { ProgressView().controlSize(.small) }
                    Button("Connect") { model.connect(token) { if $0 { token = "" } } }.disabled(token.isEmpty || model.busy)
                }
            }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
        } label: { Text("Connect to GitHub").font(.headline) }
    }

    private var connected: some View {
        VStack(alignment: .leading, spacing: 10) {
            words("Check My Repos goes through the repos your token may use and compares the names of their secrets with yours. To send secrets the other way, open a project and choose Sync to GitHub.").foregroundStyle(.secondary)
            HStack {
                Button("Check My Repos") { model.check() }.disabled(model.busy)
                if model.busy { ProgressView().controlSize(.small); Text(model.progress).foregroundStyle(.secondary) }
                Spacer()
                Button("Disconnect…") { leaving = true }.disabled(model.busy)
            }
            Toggle("After the first time, check once a day and tell me about new names", isOn: Binding(get: { model.book.daily }, set: { model.book.daily = $0; model.objectWillChange.send() }))
        }
    }

    @ViewBuilder private var empty: some View {
        let all = model.vault.wanted()
        if !all.isEmpty {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) { ForEach(all) { EmptyRow(app: app, item: $0, project: name($0.project)) } }.padding(6)
            } label: { Text("Still empty (\(all.count))").font(.headline) }
        }
    }

    @ViewBuilder private func found(_ look: GitHubLook) -> some View {
        let all = look.finds.map { ($0, model.matches($0)) }, open = all.filter { $0.1.contains { $0.state != .filled } }
        let filled = all.reduce(0) { $0 + $1.1.filter { $0.state == .filled }.count }, count = all.reduce(0) { $0 + $1.1.count }
        words("Your repos have \(count) \(count == 1 ? "secret" : "secrets"). \(filled) of them \(filled == 1 ? "has" : "have") a value in the matching project.").font(.headline)
        if !look.problems.isEmpty {
            DisclosureGroup("\(look.problems.count) \(look.problems.count == 1 ? "repo" : "repos") couldn't be read completely", isExpanded: $showProblems) {
                VStack(alignment: .leading, spacing: 4) { ForEach(look.problems.sorted { $0.key < $1.key }, id: \.key) { words("\($0.key): \($0.value)").font(.caption) } }.padding(.top, 4)
            }
        }
        ForEach(open, id: \.0.id) { find, matches in
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    TargetPicker(model: model, app: app, place: find.place)
                    ForEach(matches) { match in row(find.place, match) }
                }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
            } label: { Text(find.place.title).font(.headline) }
        }
        if open.contains(where: { $0.1.contains { $0.state != .filled && $0.state != .empty } }) {
            Button("Add \(model.toAdd) Empty \(model.toAdd == 1 ? "Entry" : "Entries")") { model.addEmpty(); app.reload() }.disabled(model.toAdd == 0 || model.busy)
            words("This adds only the names, for you to fill in. Nothing changes on GitHub.").foregroundStyle(.secondary)
        }
    }

    private func name(_ project: String) -> String? { app.projects.first { $0.id == project }?.name }

    private func row(_ place: GitHubPlace, _ match: GitHubMatch) -> some View {
        HStack {
            switch match.state {
            case .filled: Label(match.name, systemImage: "checkmark.circle").font(.body.monospaced()); Spacer(); Text("Has a value").foregroundStyle(.secondary)
            case .empty: Label(match.name, systemImage: "circle.dashed").font(.body.monospaced()); Spacer(); Text("Still empty").foregroundStyle(.orange)
            case .missing, .elsewhere:
                Toggle(isOn: Binding(get: { model.isPicked(place, match) }, set: { _ in model.toggle(place, match) })) { Text(match.name).font(.body.monospaced()) }
                Spacer()
                if case .elsewhere(let other) = match.state { Text("Same name in \(other)").foregroundStyle(.secondary) } else { Text("Not in PassRat").foregroundStyle(.orange) }
            }
        }
    }
}

/// One name that needs a value.
struct EmptyRow: View {
    @ObservedObject var app: AppModel
    let item: Wanted
    /// Set where the project isn't clear from the page.
    var project: String?
    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(item.name).font(.body.monospaced())
                Text([project.map { "\($0), \(item.environment)" }, "Empty. Found in \(item.source) on GitHub."].compactMap { $0 }.joined(separator: ". ")).font(.caption).foregroundStyle(.orange)
            }
            Spacer()
            Button("Add Value…") { app.addSecret(item.project, item.environment, item.name) }
            Button("Remove") { app.attempt { try app.vault.removeWanted(item) } }
        }
    }
}

private struct TargetPicker: View {
    @ObservedObject var model: GitHubModel
    @ObservedObject var app: AppModel
    let place: GitHubPlace

    var body: some View {
        let target = model.targets[place], project = app.projects.first { $0.id == target?.project }, name = target?.name ?? "", environment = target?.environment ?? ""
        let environments = project?.environments ?? Project.usualEnvironments
        HStack {
            Picker("Goes with", selection: Binding(get: { target?.project ?? "" }, set: choose)) {
                if project == nil { Text("New project \(name)").tag("") }
                ForEach(app.projects.filter { !$0.received }) { Text($0.name).tag($0.id) }
            }.fixedSize()
            Picker("Environment", selection: Binding(get: { environment }, set: { model.targets[place]?.environment = $0 })) {
                ForEach(environments + (environments.contains(environment) ? [] : [environment]), id: \.self) { Text($0) }
            }.labelsHidden().fixedSize()
        }
    }

    private func choose(_ id: String) {
        guard let project = app.projects.first(where: { $0.id == id }), var target = model.targets[place] else { return }
        target.project = id; target.name = project.name
        if place.environment == nil, !project.environments.contains(target.environment) { target.environment = project.environments.first ?? target.environment }
        model.targets[place] = target
    }
}

/// Sends one environment's secrets to a repo.
struct GitHubPushView: View {
    @ObservedObject var model: GitHubModel
    let project: Project
    let environment: String
    let openGitHub: () -> Void
    let close: () -> Void
    @State var search = ""
    @State var repo = ""
    @State var place = ""
    @State var places: [String] = []
    @State var rows: [GitHubRow]?
    @State var picked: Set<String> = []

    private var target: GitHubPlace { GitHubPlace(repo: repo, environment: place.isEmpty ? nil : place) }
    private var shown: [GitHubRepo] { (model.repos ?? []).filter { search.isEmpty || $0.name == repo || $0.name.localizedCaseInsensitiveContains(search) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sync \(project.name), \(environment), to GitHub").font(.headline)
            if !model.connected {
                words("PassRat isn't connected to GitHub yet.")
            } else {
                HStack {
                    TextField("Find a repo", text: $search).textFieldStyle(.roundedBorder).frame(width: 150)
                    Picker("Repo", selection: Binding(get: { repo }, set: choose)) {
                        if repo.isEmpty { Text("Choose a repo").tag("") }
                        ForEach(shown) { Text($0.name + ($0.isPrivate ? "" : " (public)")).tag($0.name) }
                    }.labelsHidden()
                }
                if !repo.isEmpty {
                    Picker("Used by", selection: Binding(get: { place }, set: { place = $0; load() })) {
                        Text("The whole repo").tag("")
                        ForEach(places, id: \.self) { Text("Only its environment \($0)").tag($0) }
                    }.fixedSize()
                }
                if let rows { list(rows) }
            }
            if !model.note.isEmpty { words(model.note) }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                if model.connected { Button("Update GitHub…", action: send).keyboardShortcut(.defaultAction).disabled(model.busy || rows == nil || picked.isEmpty) }
                else { Button("Connect…") { close(); openGitHub() }.keyboardShortcut(.defaultAction) }
            }
        }
        .padding(20).frame(width: 540)
        .onAppear(perform: start)
        .onChange(of: model.repos) { if repo.isEmpty { start() } }
    }

    @ViewBuilder private func list(_ rows: [GitHubRow]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(rows) { row in
                    HStack {
                        Toggle(isOn: Binding(get: { picked.contains(row.id) }, set: { if $0 { picked.insert(row.id) } else { picked.remove(row.id) } })) { Text(row.secret.name).font(.body.monospaced()) }.disabled(!row.canSend)
                        Spacer()
                        Text(text(row.state)).font(.caption).foregroundStyle(row.state == .other ? .orange : .secondary)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: min(CGFloat(rows.count) * 26 + 8, 240))
        if rows.contains(where: { $0.state == .other && picked.contains($0.id) }) { words("GitHub can't show or give back the value you replace.").foregroundStyle(.orange) }
        words("GitHub gets the ticked secrets after Touch ID, encrypted for this repo. Everyone who can change its workflows can use them. Nothing is deleted on GitHub.").foregroundStyle(.secondary)
    }

    private func text(_ state: GitHubRow.State) -> String {
        switch state {
        case .new: return "New on GitHub"
        case .changed: return "Changed here"
        case .same: return "Up to date"
        case .other: return "Already on GitHub"
        case .badName: return "GitHub doesn't take this name"
        case .notReady: return "Needs a choice or approval here first"
        }
    }

    private func start() {
        model.note = ""
        guard let repos = model.repos else { model.loadRepos(); return }
        // The one used last for this environment.
        guard repo.isEmpty, let link = model.book.links.first(where: { link in link.project == project.id && link.environment == environment && repos.contains { $0.name == link.place.repo } }) else { return }
        place = link.place.environment ?? ""
        places = [place].filter { !$0.isEmpty }
        repo = link.place.repo
        load(places: true)
    }
    private func choose(_ name: String) { repo = name; place = ""; places = []; load(places: true) }

    private func load(places also: Bool = false) {
        rows = nil; picked = []
        let asked = target
        guard !asked.repo.isEmpty else { return }
        model.rows(for: project, environment, in: asked) { new in
            guard target == asked else { load(places: also); return } // another one was chosen meanwhile
            rows = new; picked = Set(new.filter(\.isPicked).map(\.id))
            if also { model.environments(of: asked.repo) { if repo == asked.repo { places = $0 } } }
        }
    }

    private func send() {
        let secrets = (rows ?? []).filter { $0.canSend && picked.contains($0.id) }.map(\.secret)
        model.push(secrets, of: project, environment, to: target) { _ in
            let said = model.note
            guard said.hasPrefix("Not approved") == false else { return }
            load()
            model.note = said
        }
    }
}
