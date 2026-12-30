import PassRatCore
import SwiftUI
import UniformTypeIdentifiers

/// One export file that was read. The values stay in memory until the import is done or dropped.
private struct Picked: Identifiable {
    let id = UUID()
    let file: URL
    var content: Importer.Content?
    var problem = ""
    var project = "", environment = ""
    var replace = false
    var result = ""
    var clean = false
    var deleted = false
}

struct ImportView: View {
    @ObservedObject var model: AppModel
    @State private var files: [Picked] = []
    @State private var doomed: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    words("Choose files exported from Keysquid, or drop them here. Projects: .env, JSON, YAML or shell files, one for each project and environment. Passwords: CSV. Nothing is saved until you click Import.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose Files…", action: choose)
                }
                if files.isEmpty {
                    DisclosureGroup("How to export from Keysquid") {
                        VStack(alignment: .leading, spacing: 6) {
                            words("Run this in Terminal for each project and environment:")
                            Text("keysquid export --project NAME --env dev --format dotenv > NAME.dev.env").font(.caption.monospaced()).textSelection(.enabled)
                            words("With names like that, PassRat fills in the project and environment for you. The file has your keys in plain text, so import it right away and delete it.")
                            words("For passwords, use Keysquid's CSV export. PassRat can't open its encrypted export.")
                        }.padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                ForEach($files) { $item in GroupBox { box($item).padding(4).frame(maxWidth: .infinity, alignment: .leading) } }
            }.padding(16)
        }
        .onChange(of: files.contains { $0.content != nil && $0.result.isEmpty }) { model.hasUnsaved = $1 }
        .onDisappear { model.hasUnsaved = false }
        .onDrop(of: [.fileURL], isTargeted: nil, perform: drop)
        .alert("Delete the export file?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } })) {
            Button("Delete File", role: .destructive) { if let doomed { delete(doomed) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("It is deleted right away, not moved to the Trash. Copies in Time Machine or a synced folder's history can remain.") }
    }

    @ViewBuilder private func box(_ item: Binding<Picked>) -> some View {
        let picked = item.wrappedValue
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(picked.file.lastPathComponent).font(.headline)
                Spacer()
                Button("Close") { files.removeAll { $0.id == picked.id } }
            }
            if !picked.problem.isEmpty { words(picked.problem).foregroundStyle(.red) }
            if !picked.result.isEmpty {
                words(picked.result)
                if picked.deleted { Text("The export file is deleted.").foregroundStyle(.secondary) } else {
                    HStack {
                        words(picked.clean ? "The export file still has everything in plain text." : "Not everything was imported, so check the list before you delete the file.").foregroundStyle(.orange)
                        Spacer()
                        Button("Delete Export File…") { doomed = picked.id }
                    }
                }
            }
            switch picked.content {
            case .secrets(let found):
                if picked.result.isEmpty {
                    HStack {
                        TextField("Project", text: item.project)
                        TextField("Environment", text: item.environment).frame(width: 140)
                    }.textFieldStyle(.roundedBorder)
                    let known = existing(picked, found)
                    words("\(found.items.count) secrets: " + found.items.map(\.name).joined(separator: ", "))
                    if known > 0 { choice(item, known) }
                    HStack { Spacer(); Button("Import") { save(item, found) }.disabled(picked.project.isEmpty || picked.environment.isEmpty || found.items.isEmpty) }
                }
                left(found.left)
            case .logins(let found):
                if picked.result.isEmpty {
                    let known = found.items.filter(has).count
                    words("\(found.items.count) logins: " + found.items.prefix(30).map { $0.site.hasPrefix("name:") ? String($0.site.dropFirst(5)) : "\($0.username) on \($0.site)" }.joined(separator: ", ") + (found.items.count > 30 ? " and \(found.items.count - 30) more" : ""))
                    if known > 0 { choice(item, known) }
                    HStack { Spacer(); Button("Import") { save(item, found) }.disabled(found.items.isEmpty) }
                }
                if !found.lostColumns.isEmpty { words("PassRat has no place for these columns, so they stay only in the file: \(found.lostColumns.joined(separator: ", ")).").foregroundStyle(.orange) }
                left(found.left)
            case nil: EmptyView()
            }
        }
    }

    private func choice(_ item: Binding<Picked>, _ known: Int) -> some View {
        Picker("\(known) already in PassRat", selection: item.replace) { Text("Keep mine").tag(false); Text("Replace").tag(true) }.pickerStyle(.segmented).fixedSize()
    }

    @ViewBuilder private func left(_ list: [Importer.Left]) -> some View {
        if !list.isEmpty {
            DisclosureGroup("\(list.count) to check") {
                VStack(alignment: .leading) { ForEach(Array(list.enumerated()), id: \.offset) { words("\($0.element.what): \($0.element.why)") } }.frame(maxWidth: .infinity, alignment: .leading)
            }.foregroundStyle(.orange)
        }
    }

    private func has(_ login: Vault.NewLogin) -> Bool { model.logins.contains { $0.site == login.site && $0.username == login.username } }
    private func project(_ picked: Picked) -> Project? { model.projects.first { $0.name.lowercased() == picked.project.trimmingCharacters(in: .whitespaces).lowercased() } }
    private func existing(_ picked: Picked, _ found: Importer.Secrets) -> Int {
        guard let project = project(picked) else { return 0 }
        let names = Set(model.vault.secrets(project: project.id, environment: picked.environment).map(\.name))
        return found.items.filter { names.contains($0.name) }.count
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true // .env
        Surroundings.pickLater(panel, read)
    }

    private func read(_ urls: [URL]) {
        for url in urls {
            var picked = Picked(file: url)
            (picked.project, picked.environment) = Importer.guess(from: url)
            do { picked.content = try Importer.read(url) } catch let error as Importer.Problem { picked.problem = error.localizedDescription } catch { picked.problem = "PassRat can't read that file." }
            files.append(picked)
        }
    }

    private func save(_ item: Binding<Picked>, _ found: Importer.Secrets) {
        let picked = item.wrappedValue, environment = picked.environment.trimmingCharacters(in: .whitespaces)
        do {
            guard Project.isEnvironment(environment) else { throw PassRatError.badEnvironment }
            let target = try project(picked) ?? model.vault.addProject(name: picked.project, environments: Array(NSOrderedSet(array: Project.usualEnvironments + [environment])) as! [String])
            let names = Set(model.vault.secrets(project: target.id, environment: environment).map(\.name))
            let new = found.items.filter { picked.replace || !names.contains($0.name) }
            if !new.isEmpty { try model.vault.saveSecrets(new, project: target.id, environment: environment) }
            done(item, new.count, found.items.count - new.count, "secrets in \(target.name), \(environment)", found.left.isEmpty)
        } catch { item.wrappedValue.problem = error.localizedDescription }
        model.reload()
    }

    private func save(_ item: Binding<Picked>, _ found: Importer.Logins) {
        let new = found.items.filter { item.wrappedValue.replace || !has($0) }
        do {
            try model.vault.save(new)
            done(item, new.count, found.items.count - new.count, "logins", found.left.isEmpty && found.lostColumns.isEmpty)
        } catch { item.wrappedValue.problem = error.localizedDescription }
        model.reload()
    }

    private func done(_ item: Binding<Picked>, _ added: Int, _ kept: Int, _ what: String, _ clean: Bool) {
        item.wrappedValue.problem = ""
        item.wrappedValue.result = "Imported \(added) \(what)." + (kept > 0 ? " Kept yours for \(kept), so the values in the file were not used." : "")
        item.wrappedValue.clean = clean && kept == 0
    }

    /// Files that were dragged into the window.
    func drop(_ providers: [NSItemProvider]) -> Bool { Self.open(providers, read) }
    static func open(_ providers: [NSItemProvider], _ read: @escaping ([URL]) -> Void) -> Bool {
        for provider in providers { _ = provider.loadObject(ofClass: URL.self) { url, _ in if let url { DispatchQueue.main.async { read([url]) } } } }
        return true
    }

    private func delete(_ id: UUID) {
        for index in files.indices where files[index].id == id { delete(at: index) }
    }
    private func delete(at index: Int) {
        do { try FileManager.default.removeItem(at: files[index].file); files[index].deleted = true; files[index].content = nil } catch { files[index].problem = "The file could not be deleted. Delete it in Finder." }
    }
}
