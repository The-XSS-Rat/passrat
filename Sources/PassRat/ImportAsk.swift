import PassRatCore
import SwiftUI

/// Secrets an agent found on this Mac and wants in a project. The values were read once and are only here, in memory.
struct ImportAsk {
    struct Item: Identifiable { let id: Int; let name, place: String; let value: String? }
    let agent: String
    let project: Project
    let environment: String
    let items: [Item]
}

extension Service {
    func importSecrets(_ request: Request, _ agent: Agent, _ project: Project, _ environment: String) -> Reply {
        let pointers = request.pointers ?? [], names = pointers.map(\.name)
        guard !pointers.isEmpty, pointers.count <= 50 else { return Reply(ok: false, message: "Give 1 to 50 secrets.") }
        if let bad = names.first(where: { !Secret.isName($0) }) { return Reply(ok: false, message: "“\(bad.prefix(60))” can't be used. \(PassRatError.badSecretName.localizedDescription)") }
        guard Set(names).count == names.count else { return Reply(ok: false, message: "Give each secret its own name.") }
        let taken = Set(vault.secrets(project: project.id, environment: environment).map(\.name)).intersection(names).sorted()
        guard taken.isEmpty else { return Reply(ok: false, message: "Already in \(project.name), \(environment): \(taken.joined(separator: ", ")). An import never replaces a secret. Leave these out or use another name.") }

        var items: [ImportAsk.Item] = [], problems: [String] = []
        for (index, pointer) in pointers.enumerated() {
            do {
                let value = try pointer.read(folder: request.folder ?? "/")
                let place = [pointer.file, pointer.key, pointer.after.map { "after “\($0)”" }].compactMap { $0 }.joined(separator: ", ")
                items.append(.init(id: index, name: pointer.name, place: clean(place, 400), value: value))
            } catch { problems.append("- \(pointer.name): \(error.localizedDescription)") }
        }
        guard problems.isEmpty else { return Reply(ok: false, message: "Nothing was imported and the person wasn't asked yet. Fix these first:\n" + problems.joined(separator: "\n")) }
        let ask = ImportAsk(agent: agent.name, project: project, environment: environment, items: items)
        let shown = DispatchQueue.main.sync { showImport?(ask) ?? false }
        return shown ? Reply(ok: true, message: "PassRat shows the person the list. Nothing is saved until they approve it. Call list_secrets later to see what was saved. The original files are not changed.")
            : Reply(ok: false, message: "Another import is already open. The person needs to finish or close it first.")
    }
}

struct ImportAskView: View {
    let ask: ImportAsk
    let vault: Vault
    let log: ActivityLog
    let unlock: Unlock
    let close: () -> Void
    @State private var left: Set<Int> = []
    @State private var problem = ""
    @State private var busy = false

    private var chosen: [ImportAsk.Item] { ask.items.filter { $0.value != nil && !left.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(ask.agent) found secrets for \(ask.project.name), \(ask.environment)").font(.headline)
            Text("PassRat read them from these files on this Mac. It didn't send the values to \(ask.agent). The files stay as they are, so the values are still in them.").font(.callout).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(ask.items) { item in
                        Toggle(isOn: Binding(get: { item.value != nil && !left.contains(item.id) }, set: { if $0 { left.remove(item.id) } else { left.insert(item.id) } })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).font(.body.monospaced())
                                Text(item.place).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                if let value = item.value { Text("\(value.count) characters").font(.caption).foregroundStyle(.secondary) } else {
                                    Text("No value found there. Ask \(ask.agent) to look again.").font(.caption).foregroundStyle(.orange)
                                }
                            }
                        }.disabled(item.value == nil)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }.frame(height: min(CGFloat(ask.items.count) * 62 + 10, 320))
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Don't Import", action: close).keyboardShortcut(.cancelAction)
                Button(chosen.count == 1 ? "Import…" : "Import \(chosen.count)…", action: save).disabled(chosen.isEmpty || busy)
            }
        }.padding(20).frame(width: 540)
    }

    private func save() {
        let chosen = chosen, vault = vault, ask = ask
        busy = true
        problem = ""
        unlock.approve("import \(chosen.count == 1 ? chosen[0].name : "\(chosen.count) secrets") into \(ask.project.name), \(ask.environment)", { _ in
            // One could have been added while this was open.
            guard Set(vault.secrets(project: ask.project.id, environment: ask.environment).map(\.name)).isDisjoint(with: chosen.map(\.name)) else { throw PassRatError.secretExists }
            try vault.saveSecrets(chosen.map { .init(name: $0.name, value: $0.value!) }, project: ask.project.id, environment: ask.environment)
        }) { text in
            busy = false
            if let text { problem = text; return }
            log.add(Activity(agent: ask.agent, what: "Imported \(chosen.map(\.name).joined(separator: ", "))", project: ask.project.name, environment: ask.environment, ok: true))
            close()
        }
    }
}
