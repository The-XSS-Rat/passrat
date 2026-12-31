import CoreImage.CIFilterBuiltins
import PassRatCore
import SwiftUI

/// Devices with a serial key, the person's own or someone else's: approval, and what each may open.
struct PeopleView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var join: JoinModel
    @ObservedObject var app: AppModel
    @State private var editing: Person?
    @State private var doomed: Person?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                words("A device with a serial key gets only what you share with it. It can change that only if you allow it under Edit.").foregroundStyle(.secondary)
                Spacer()
                Button("New Serial Key…", action: app.newSerial).disabled(model.worker == nil)
            }.padding(12)
            // A Mac that hands out keys itself doesn't need one.
            if model.worker == nil || join.state != .none { JoinBox(join: join) }
            if app.people.isEmpty && model.state.serials.isEmpty {
                if model.worker == nil { ScrollView { WorkerBox(model: model) } } else { Empty(title: "No devices yet", text: "Make a serial key for one device: your other Mac, your iPhone, or someone's PC. PassRat there asks for it.", icon: "laptopcomputer.and.iphone") }
            } else {
                List {
                    ForEach(model.state.serials) { serial in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(serial.name).font(.headline)
                                if let number = serial.number {
                                    Text(number).font(.title.monospacedDigit())
                                    Text("Allow it only when \(serial.name) shows the same number. If it isn't with you, ask by phone or in person.").foregroundStyle(.secondary)
                                    if hasInbox && serial.readsMail { words("It may then also read every mail in the sign-up inbox, and so reset the accounts registered with it. You can turn that off with Edit, once it is allowed.").foregroundStyle(.orange) }
                                } else { Text(serial.used ? "The serial key was used. Waiting for the device to show a number." : "Not used yet. Works until \(serial.expires.formatted(date: .abbreviated, time: .shortened)).").foregroundStyle(.secondary) }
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
                                if person.mayEdit { Label("May add, change and delete", systemImage: "pencil").font(.caption) }
                                if waiting > 0 { Text("\(waiting) shared items still need your approval. Choose Edit, then Save.").font(.caption).foregroundStyle(.orange) }
                                Text("Device \(person.id.prefix(6).uppercased())").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Edit…") { editing = person }
                            Button("Remove…") { doomed = person }
                        }.padding(.vertical, 4)
                    }
                }
            }
            if let phones = model.phones, model.worker != nil { Divider(); PhoneBox(model: phones, add: app.newPhone) }
            if !model.note.isEmpty { Divider(); Text(model.note).padding(12) }
        }
        .disabled(model.busy)
        .onAppear { model.note = "" }
        .sheet(item: $editing) { EditPersonView(model: model, app: app, person: $0) { editing = nil } }
        .alert("Remove this device?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed) { person in
            Button("Remove", role: .destructive) { model.remove(person) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\($0.name) gets nothing new from now on, and the device deletes what you shared when it next connects. If it's lost or someone else's, replace the passwords and keys it could open, because those may have been read. PassRat marks the secrets and files. It can come back later with a new serial key.") }
    }

    private var hasInbox: Bool { app.service.mailbox?.isOn == true }

    private func summary(_ person: Person) -> String {
        let projects = app.projects.filter { person.shared.contains($0.id) }.map(\.name), all = person.shared.contains(Sharing.logins)
        // A single item under something shared whole adds nothing.
        let rest = person.shared.filter { scope in scope.contains("/") && !(all && scope.hasPrefix("login/")) && !person.shared.contains(String(scope.prefix { $0 != "/" })) }.count
        let parts = (all ? ["All logins"] : []) + (person.shared.contains(Sharing.codes) ? ["All sign-in codes"] : []) + (projects.isEmpty ? [] : ["All of \(projects.joined(separator: ", "))"]) + (rest == 0 ? [] : ["\(rest) single \(rest == 1 ? "item" : "items")"])
        let inbox = hasInbox && app.vault.mailReaders.contains { $0.id == person.id.lowercased() } ? ["Sign-up inbox"] : []
        return parts.isEmpty && inbox.isEmpty ? "Nothing shared" : (parts + inbox).joined(separator: ", and ")
    }
}

/// Whole projects, or single secrets, files and logins.
struct ShareChoice: View {
    @ObservedObject var app: AppModel
    @Binding var shared: Set<String>
    @State private var search = ""

    private var projects: [Project] { app.projects.filter { !$0.received } }
    private var logins: [Login] { app.logins.filter { !$0.received && (search.isEmpty || "\($0.title) \($0.username)".localizedCaseInsensitiveContains(search)) } }

    var body: some View {
        TextField("Search", text: $search).textFieldStyle(.roundedBorder)
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(projects) { project in
                    Toggle(isOn: on(project.id)) { Text("All of \(project.name)").bold() }
                    if !shared.contains(project.id) {
                        ForEach(singles(project).filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }, id: \.scope) { item in Toggle(item.title, isOn: on(item.scope)).padding(.leading, 20) }
                    } else { Text("Also what you add to it later.").font(.caption).foregroundStyle(.secondary).padding(.leading, 20) }
                }
                Toggle(isOn: on(Sharing.logins)) { Text("All logins").bold() }
                if shared.contains(Sharing.logins) { Text("Also the ones you save later.").font(.caption).foregroundStyle(.secondary).padding(.leading, 20) } else {
                    ForEach(logins) { login in Toggle("\(login.title) \(login.username)", isOn: on("login/\(login.site)/\(login.username)")).padding(.leading, 20) }
                }
                Toggle(isOn: on(Sharing.codes)) { Text("All sign-in codes").bold() }
                if shared.contains(Sharing.codes) { Text("Also the ones you add later. The device can then make them by itself, so share them only with your own.").font(.caption).foregroundStyle(.secondary).padding(.leading, 20) }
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

/// Off for every device until the owner turns it on.
struct EditsChoice: View {
    @Binding var edits: Bool
    let shared: Set<String>

    var body: some View {
        Toggle("This device may add, change and delete what you share with it", isOn: $edits)
        if edits {
            words("Only for your own device. This Mac takes its changes without asking for Touch ID, and a delete there deletes it everywhere."
                  + (shared.contains(Sharing.logins) ? "" : " It can add logins only when you share all logins."))
                .font(.callout).foregroundStyle(.orange)
        }
    }
}

/// On for every device until the owner turns it off. Only there while this Mac has the inbox.
struct MailboxChoice: View {
    @ObservedObject var app: AppModel
    /// Nothing for a device that is still to come.
    var person: Person?
    @Binding var shared: Set<String>

    var body: some View {
        if app.service.mailbox?.isOn == true {
            Toggle("Sign-up inbox", isOn: Binding(get: { !shared.contains(Sharing.noMailbox) }, set: { if $0 { shared.remove(Sharing.noMailbox) } else { shared.insert(Sharing.noMailbox) } }))
            if shared.contains(Sharing.noMailbox) { words("This device can't read the sign-up inbox. Mails it already fetched disappear there the next time it syncs.").font(.callout).foregroundStyle(.secondary) } else if !app.vault.hasMailPlace(person) {
                words("Only \(Mailbox.mostReaders) devices can read the sign-up inbox, and this one may not be among them. Turn it off for another one first.").font(.callout).foregroundStyle(.orange)
            } else {
                words("This device can read every mail in the sign-up inbox, and so reset the accounts registered with it.").font(.callout).foregroundStyle(.orange)
            }
        }
    }
}

struct EditPersonView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var app: AppModel
    let person: Person
    let close: () -> Void
    @State private var name = ""
    @State private var shared: Set<String> = []
    @State private var edits = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("What \(person.name) may open").font(.headline)
            TextField("Name", text: $name)
            ShareChoice(app: app, shared: $shared)
            MailboxChoice(app: app, person: person, shared: $shared)
            EditsChoice(edits: $edits, shared: shared)
            words("Something you turn off may have been opened already. PassRat marks secrets and files, so you know what to replace.").foregroundStyle(.secondary)
            if !model.note.isEmpty { words(model.note).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save…") { model.edit(person, name: name, shared: shared, edits: edits) { if $0 { app.reload(); close() } } }.keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }.padding(20).roomy().disabled(model.busy).onAppear { name = person.name; shared = person.shared; edits = person.mayEdit; model.note = "" }
    }
}

/// Holds exactly this text, so scanning is the same as pasting.
func qrCode(_ text: String) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8); filter.correctionLevel = "M"
    guard let image = filter.outputImage, let picture = CIContext().createCGImage(image, from: image.extent) else { return nil }
    return NSImage(cgImage: picture, size: image.extent.size)
}

/// Makes a serial key. In its own window, which stays out of screenshots.
struct NewSerialView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var app: AppModel
    let close: () -> Void
    @State var name = ""
    @State private var shared: Set<String> = []
    @State private var edits = false
    @State var made = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if made.isEmpty {
                Text("New serial key").font(.headline)
                TextField("Name", text: $name, prompt: Text("MacBook Air, my iPhone, or Sam"))
                Text("Share these")
                ShareChoice(app: app, shared: $shared)
                MailboxChoice(app: app, shared: $shared)
                EditsChoice(edits: $edits, shared: shared)
                words("The key works for one device, once, within 7 days. The device gets nothing until you approve it here.").foregroundStyle(.secondary)
            } else {
                Text("Serial key for \(name)").font(.headline)
                if let code = qrCode(made) {
                    Image(nsImage: code).interpolation(.none).resizable().frame(width: 220, height: 220).padding(12).background(.white, in: RoundedRectangle(cornerRadius: 8))
                        .frame(maxWidth: .infinity).accessibilityLabel("QR code of the serial key")
                }
                Text(made).font(.body.monospaced()).textSelection(.enabled)
                words("Scan the code in PassRat on the iPhone, or paste the key in PassRat on the other device. For someone else, send it in a private way: a picture of the code works like the key. PassRat can't show it again. When it was used, a number appears here under Devices and on the device.").foregroundStyle(.secondary)
            }
            if !model.note.isEmpty { words(model.note).foregroundStyle(.red) }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(made.isEmpty ? "Cancel" : "Close", action: close).keyboardShortcut(.cancelAction)
                if made.isEmpty { Button("Make Key") { model.makeSerial(name, shared, edits: edits) { made = $0 } }.keyboardShortcut(.defaultAction).disabled(name.isEmpty || shared.subtracting([Sharing.noMailbox]).isEmpty) } else {
                    Button(copied ? "Copied" : "Copy") {
                        Surroundings.prepare(Surroundings.board, .currentHostOnly)
                        Surroundings.board.setString(made, forType: .string)
                        copied = true
                    }.keyboardShortcut(.defaultAction)
                }
            }
        }.padding(20).roomy().disabled(model.busy).onAppear { model.note = "" }
    }
}
