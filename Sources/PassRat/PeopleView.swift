import PassRatCore
import SwiftUI

/// Other people's PCs: serial keys, approval, and what each may open.
struct PeopleView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var app: AppModel
    @State private var editing: Person?
    @State private var doomed: Person?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Someone else's PC gets only what you share with it, and can't change anything.").foregroundStyle(.secondary)
                Spacer()
                Button("New Serial Key…", action: app.newSerial).disabled(model.worker == nil)
            }.padding(12)
            if app.people.isEmpty && model.state.serials.isEmpty {
                if model.worker == nil { ScrollView { WorkerBox(model: model) } } else { Empty(title: "Nobody yet", text: "Make a serial key for one PC. PassRat for Windows asks for it.", icon: "person.2") }
            } else {
                List {
                    ForEach(model.state.serials) { serial in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(serial.name).font(.headline)
                                if let number = serial.number {
                                    Text(number).font(.title.monospacedDigit())
                                    Text("Ask \(serial.name) by phone or in person which number the PC shows. Allow it only when it's the same.").foregroundStyle(.secondary)
                                } else { Text(serial.used ? "The serial key was used. Waiting for the PC to show a number." : "Not used yet. Works until \(serial.expires.formatted(date: .abbreviated, time: .shortened)).").foregroundStyle(.secondary) }
                                Text("Code \(serial.code)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if serial.number != nil { Button("Allow…") { model.allow(serial) } }
                            Button("Cancel Key") { model.cancel(serial) }
                        }.padding(.vertical, 4)
                    }
                    ForEach(app.people) { person in
                        let waiting = app.vault.waiting(for: person)
                        HStack {
                            VStack(alignment: .leading) {
                                Text(person.name).font(.headline)
                                Text(summary(person)).foregroundStyle(.secondary)
                                if waiting > 0 { Text("\(waiting) shared items still need your approval. Choose Edit, then Save.").font(.caption).foregroundStyle(.orange) }
                                Text("PC \(person.id.prefix(6).uppercased())").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Edit…") { editing = person }
                            Button("Remove…") { doomed = person }
                        }.padding(.vertical, 4)
                    }
                }
            }
            if !model.note.isEmpty { Divider(); Text(model.note).padding(12) }
        }
        .disabled(model.busy)
        .onAppear { model.note = "" }
        .sheet(item: $editing) { EditPersonView(model: model, app: app, person: $0) { editing = nil } }
        .alert("Remove this PC?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed) { person in
            Button("Remove", role: .destructive) { model.remove(person) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\($0.name) gets nothing new from now on, and the PC deletes its copy when it next connects. What was opened before can't be taken back, so replace those keys. PassRat marks them.") }
    }

    private func summary(_ person: Person) -> String {
        let projects = app.projects.filter { person.shared.contains($0.id) }.map(\.name), rest = person.shared.count - projects.count
        let parts = (projects.isEmpty ? [] : ["All of \(projects.joined(separator: ", "))"]) + (rest == 0 ? [] : ["\(rest) single \(rest == 1 ? "item" : "items")"])
        return parts.isEmpty ? "Nothing shared" : parts.joined(separator: ", and ")
    }
}

/// Whole projects, or single secrets, files and logins.
struct ShareChoice: View {
    @ObservedObject var app: AppModel
    @Binding var shared: Set<String>

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(app.projects) { project in
                    Toggle(isOn: on(project.id)) { Text("All of \(project.name)").bold() }
                    if !shared.contains(project.id) {
                        ForEach(singles(project), id: \.scope) { item in Toggle(item.title, isOn: on(item.scope)).padding(.leading, 20) }
                    } else { Text("Also what you add to it later.").font(.caption).foregroundStyle(.secondary).padding(.leading, 20) }
                }
                if !app.logins.isEmpty {
                    Text("Logins").bold()
                    ForEach(app.logins) { login in Toggle("\(login.title) \(login.username)", isOn: on("login/\(login.site)/\(login.username)")).padding(.leading, 20) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: 240)
    }

    private func singles(_ project: Project) -> [(scope: String, title: String)] {
        var seen: Set<String> = []
        return app.vault.secrets(project: project.id).map { ("\(project.id)/\($0.environment)/\($0.name)", "\($0.environment): \($0.name)") }.filter { seen.insert($0.0).inserted }
            + app.vault.files(project: project.id).map { ($0.scope, "File: \($0.name)") }
    }
    private func on(_ scope: String) -> Binding<Bool> { Binding(get: { shared.contains(scope) }, set: { if $0 { shared.insert(scope) } else { shared.remove(scope) } }) }
}

private struct EditPersonView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var app: AppModel
    let person: Person
    let close: () -> Void
    @State private var name = ""
    @State private var shared: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("What \(person.name) may open").font(.headline)
            TextField("Name", text: $name)
            ShareChoice(app: app, shared: $shared)
            words("Something you turn off may have been opened already. PassRat marks it, so you know what to replace.").foregroundStyle(.secondary)
            if !model.note.isEmpty { words(model.note).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save…") { model.edit(person, name: name, shared: shared) { if $0 { app.reload(); close() } } }.keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }.padding(20).frame(width: 460).disabled(model.busy).onAppear { name = person.name; shared = person.shared; model.note = "" }
    }
}

/// Makes a serial key. In its own window, which stays out of screenshots.
struct NewSerialView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var app: AppModel
    let close: () -> Void
    @State private var name = ""
    @State private var shared: Set<String> = []
    @State private var made = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if made.isEmpty {
                Text("New serial key").font(.headline)
                TextField("Who is it for?", text: $name)
                Text("Share these")
                ShareChoice(app: app, shared: $shared)
                words("The key works for one PC, once, within 7 days. The PC gets nothing until you approve it here.").foregroundStyle(.secondary)
            } else {
                Text("Serial key for \(name)").font(.headline)
                Text(made).font(.body.monospaced()).textSelection(.enabled)
                words("Give it to \(name) in a private way. PassRat can't show it again. When the PC used it, a number appears under People here and on the PC.").foregroundStyle(.secondary)
            }
            if !model.note.isEmpty { words(model.note).foregroundStyle(.red) }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(made.isEmpty ? "Cancel" : "Close", action: close).keyboardShortcut(.cancelAction)
                if made.isEmpty { Button("Make Key") { model.makeSerial(name, shared) { made = $0 } }.keyboardShortcut(.defaultAction).disabled(name.isEmpty || shared.isEmpty) } else {
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.prepareForNewContents(with: .currentHostOnly)
                        NSPasteboard.general.setString(made, forType: .string)
                        copied = true
                    }.keyboardShortcut(.defaultAction)
                }
            }
        }.padding(20).frame(width: 480).disabled(model.busy).onAppear { model.note = "" }
    }
}
