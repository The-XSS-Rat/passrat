import PassRatCore
import SwiftUI

/// Picks saved logins to copy into a project.
struct PickView: View {
    @ObservedObject var model: AppModel
    let project: Project
    let environment: String
    let close: () -> Void
    @State var picked: [String: String] = [:]
    @State private var search = ""
    @State private var usernames = true
    @State private var problem = ""
    @State private var busy = false

    private var shown: [Login] { model.logins.filter { search.isEmpty || "\($0.title) \($0.username)".localizedCaseInsensitiveContains(search) } }
    private var picks: [Pick] { model.logins.compactMap { login in picked[login.id].map { Pick(id: login.id, name: $0) } } }
    private var taken: Set<String> { Set(model.vault.secrets(project: project.id, environment: environment).map(\.name)) }

    /// Who can use what is copied here.
    private var readers: String? {
        let names = model.agents.filter { $0.grants[project.id]?.contains(environment) == true }.map(\.name) + model.people.filter { $0.shared.contains(project.id) }.map(\.name)
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    private var trouble: String? {
        var names: [String] = []
        for pick in picks {
            guard Secret.isName(pick.name) else { return PassRatError.badSecretName.localizedDescription }
            names.append(pick.name)
            if usernames, model.logins.first(where: { $0.id == pick.id })?.username.isEmpty == false { names.append(pick.usernameName) }
        }
        return Set(names).count == names.count && taken.isDisjoint(with: names) ? nil : PassRatError.secretExists.localizedDescription
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add saved logins to \(project.name), \(environment)").font(.headline)
            Text("The project gets a copy. When you change the password later, change it here too.").font(.callout)
            if let readers { Text("Can use everything here: \(readers).").font(.callout).foregroundStyle(.orange) }
            TextField("Search", text: $search).textFieldStyle(.roundedBorder)
            List(shown) { login in
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: Binding(get: { picked[login.id] != nil }, set: { pick(login, $0) })) {
                        Text(login.title) + Text(login.username.isEmpty ? "" : "  \(login.username)").foregroundColor(.secondary)
                    }.disabled(!login.ready)
                    if !login.ready { Text("Waiting for approval on your other Mac.").font(.caption).foregroundStyle(.orange) }
                    if let version = login.version { Text("Two passwords exist. This one was \(version).").font(.caption).foregroundStyle(.orange) }
                    if picked[login.id] != nil {
                        TextField("Name", text: Binding(get: { picked[login.id] ?? "" }, set: { picked[login.id] = $0 })).font(.body.monospaced()).textFieldStyle(.roundedBorder).padding(.leading, 20)
                    }
                }.padding(.vertical, 2)
            }.frame(height: 300)
            Toggle("Also add the username", isOn: $usernames)
            if let text = problem.isEmpty ? trouble : problem { Text(text).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button(picks.count > 1 ? "Add \(picks.count)…" : "Add…", action: add).keyboardShortcut(.defaultAction).disabled(picks.isEmpty || trouble != nil || busy)
            }
        }
        .padding(20).frame(width: 520)
    }

    private func pick(_ login: Login, _ on: Bool) {
        problem = ""
        picked[login.id] = on ? Pick.names([login], taken: taken.union(picks.flatMap { [$0.name, $0.usernameName] }))[login.id] : nil
    }

    private func add() {
        let picks = picks, usernames = usernames, vault = model.vault, project = project.id, environment = environment
        busy = true
        problem = ""
        model.service.unlock.approve("copy \(picks.count == 1 ? "a password" : "\(picks.count) passwords") into \(self.project.name), \(environment)", {
            try vault.copyLogins(picks, usernames: usernames, project: project, environment: environment, context: $0)
        }) { text in
            busy = false
            model.reload()
            if let text { problem = text } else { close() }
        }
    }
}
