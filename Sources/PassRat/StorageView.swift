import PassRatCore
import SwiftUI

/// Where the vault is, which Macs share it, and moving it.
struct StorageView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var app: AppModel
    private enum Sheet: String, Identifiable { case toCloud, fromCloud, key, choose, save, restore; var id: String { rawValue } }
    @State private var sheet: Sheet?
    @State private var stopping = false
    @State private var doomed: Mac?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                part("Where your vault is") { place }
                part("Macs with the whole vault") {
                    macs
                    words("To share only some items with a Mac, iPhone or PC, make a serial key under Devices.").foregroundStyle(.secondary)
                }
                part("Backup") {
                    words("One file with everything in it, locked with a passphrase. Keep one somewhere safe: if you lose all your Macs, nothing else can open the vault, also not the copy in R2.")
                    HStack { Button("Save Backup…") { sheet = .save }; Button("Restore Backup…") { sheet = .restore } }
                }
                if let problem = model.state.problem { words(problem).foregroundStyle(.red) }
                if !model.note.isEmpty { words(model.note) }
            }.padding(16).frame(maxWidth: 620, alignment: .leading)
        }
        .disabled(model.busy)
        .overlay { if model.busy { ProgressView() } }
        .sheet(item: $sheet) { which in
            let close = { sheet = nil }
            switch which {
            case .toCloud: MoveToCloudView(model: model, app: app, close: close)
            case .fromCloud: MoveFromCloudView(model: model, people: !app.people.isEmpty || !model.state.serials.isEmpty, close: close)
            case .key: ReplaceKeyView(model: model, close: close)
            case .choose: ChooseView(model: model, app: app, close: close)
            case .save: BackupView(vault: app.vault, restoring: false, close: close)
            case .restore: BackupView(vault: app.vault, restoring: true, close: close)
            }
        }
        .alert("Remove \(name(doomed))?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed) { mac in
            Button("Remove", role: .destructive) { model.remove(mac) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("It gets nothing new from now on, and your other Macs drop it too. It keeps the passwords it already has, behind its own Touch ID or password. PassRat marks the secrets and files it could open, so you know what to replace.\(model.state.home == .cloud ? " Also delete its token in Cloudflare, under R2, API Tokens." : "")") }
        .alert("Stop sharing on this Mac?", isPresented: $stopping) {
            Button("Stop Sharing", role: .destructive) { model.stop() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This Mac keeps everything it can open. Later changes no longer reach your other Mac, and this Mac's files are deleted from the shared place.") }
    }

    private func part<V: View>(_ title: String, @ViewBuilder _ content: () -> V) -> some View {
        GroupBox { VStack(alignment: .leading, spacing: 10) { content() }.padding(6).frame(maxWidth: .infinity, alignment: .leading) } label: { Text(title).font(.headline) }
    }

    @ViewBuilder private var place: some View {
        switch model.state.home {
        case nil: Label("On this Mac only", systemImage: "laptopcomputer")
        case .folder: Label(model.state.folder == ShareModel.usual?.path ? "iCloud Drive, with a full copy on this Mac" : "\(model.state.folder ?? ""), with a full copy on this Mac", systemImage: "icloud")
        case .cloud: Label("Your R2 bucket \(model.state.bucket ?? ""), with a full copy on this Mac", systemImage: "externaldrive.badge.icloud")
        }
        if model.state.moving, !model.state.sharedWith.isEmpty || !model.state.waitingFor.isEmpty {
            words(model.state.home == .cloud ? "Your other Mac uses iCloud Drive, so changes go both ways through it. That can stay like this. To use only R2, open Storage there and choose Move to R2, with the same bucket."
                  : "Moving to iCloud Drive. Your other Mac still uses R2, and changes keep going both ways. Open Storage there too and choose Move Out of R2.").foregroundStyle(.orange)
        }
        if !model.state.leaveOut.isEmpty { words("Only on this Mac: \(names(model.state.leaveOut)).").foregroundStyle(.secondary) }
        HStack {
            if model.state.home == .cloud {
                Button("Move Out of R2…") { sheet = .fromCloud }
                Button("Replace Key…") { sheet = .key }
            } else { Button("Move to R2…") { sheet = .toCloud } }
            if model.state.isOn { Button("Choose What Is Shared…") { sheet = .choose } }
        }
    }

    private func names(_ ids: Set<String>) -> String {
        ((ids.contains(Sharing.logins) ? ["all logins"] : []) + app.projects.filter { ids.contains($0.id) }.map(\.name)).joined(separator: ", ")
    }

    @ViewBuilder private var macs: some View {
        if !model.state.isOn {
            if let folder = ShareModel.usual {
                words("Use the same vault on all your Macs. Click Share on each one. They find each other through iCloud Drive, so only Macs on your Apple Account can join, and you approve each with Touch ID.")
                HStack { Button("Share") { model.share(in: folder) }; Button("Another Folder…", action: choose) }
            } else {
                words("iCloud Drive is off on this Mac. Turn it on in System Settings, choose another folder that syncs to both Macs, or move to R2.")
                Button("Choose Folder…", action: choose)
            }
        } else {
            ForEach(model.state.sharedWith) { mac in
                HStack { Label("Shared with \(name(mac))", systemImage: "checkmark.circle.fill"); Spacer(); Button("Remove…") { doomed = mac } }
            }
            ForEach(model.state.waitingFor) { mac in
                HStack { Label("Waiting for \(name(mac))", systemImage: "hourglass"); Spacer(); Button("Remove…") { doomed = mac } }
            }
            ForEach(model.state.found) { found in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Found \(found.mac.name == "Mac" ? "another Mac" : found.mac.name)").font(.headline)
                        Text(found.number).font(.title.monospacedDigit())
                        words("Allow it only if it's your own Mac and both show this number.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Allow…") { model.allow(found) }
                }
            }
            if model.state.found.isEmpty {
                if !model.state.waitingFor.isEmpty {
                    words("Approve this Mac there too, or look again on both.")
                } else if model.state.looking {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        words(model.state.folder == nil ? "Looking for your other Mac. On that Mac, open Storage and choose Move to R2, with the same bucket." : "Looking for your other Mac. Click Share With My Macs in PassRat there too. iCloud can take a minute.")
                    }
                } else if model.state.sharedWith.isEmpty { words("No other Mac yet.") }
            }
            HStack {
                if !model.state.looking { Button(model.state.sharedWith.isEmpty ? "Look Again" : "Add Another Mac") { model.share(in: model.state.folder.map { URL(fileURLWithPath: $0) } ?? ShareModel.usual) } }
                if model.state.home == .folder { Button("Stop Sharing…") { stopping = true } }
            }
        }
    }

    private func name(_ mac: Mac?) -> String { mac.map { $0.name == "Mac" ? "your other Mac" : $0.name } ?? "" }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.share(in: url.lastPathComponent == "PassRat" ? url : url.appendingPathComponent("PassRat"))
    }
}

/// Everything, or only some projects.
private struct Choice: View {
    @ObservedObject var app: AppModel
    @Binding var leaveOut: Set<String>

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Logins (\(app.logins.filter { !$0.received }.count))", isOn: on(Sharing.logins))
            ForEach(app.projects.filter { !$0.received }) { project in Toggle("\(project.name) (\(app.vault.secrets(project: project.id).count) secrets, \(app.vault.files(project: project.id).count) files)", isOn: on(project.id)) }
        }
    }
    private func on(_ id: String) -> Binding<Bool> { Binding(get: { !leaveOut.contains(id) }, set: { if $0 { leaveOut.remove(id) } else { leaveOut.insert(id) } }) }
}

private struct ChooseView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var app: AppModel
    let close: () -> Void
    @State private var leaveOut: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose what is shared").font(.headline)
            words("What you turn off stays on this Mac and gets no more changes from your other Mac's copy. A copy your other Mac already has stays there.")
            Choice(app: app, leaveOut: $leaveOut)
            HStack { Spacer(); Button("Cancel", action: close).keyboardShortcut(.cancelAction); Button("Save") { model.setLeaveOut(leaveOut); close() }.keyboardShortcut(.defaultAction) }
        }.padding(20).frame(width: 440).onAppear { leaveOut = model.state.leaveOut }
    }
}

struct MoveToCloudView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var app: AppModel
    let close: () -> Void
    @State private var address = ""
    @State private var bucket = ""
    @State private var id = ""
    @State private var secret = ""
    @State private var leaveOut: Set<String> = []
    @State private var tidy = false
    @State private var help = true

    private var place: R2Place? { R2Place(address: address, bucket: bucket) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Move to R2").font(.headline)
            DisclosureGroup("Make the bucket and key in Cloudflare", isExpanded: $help) {
                VStack(alignment: .leading, spacing: 4) {
                    words("1. In the Cloudflare dashboard, open R2 and create a bucket. Keep it private.")
                    words("2. In the bucket's settings, copy the S3 API address.")
                    words("3. On the R2 overview page, next to API Tokens, choose Manage and create a token with Object Read & Write, for this bucket only.")
                    words("4. Copy the Access Key ID and the Secret Access Key. Cloudflare shows the secret once.")
                    Link("Open Cloudflare R2", destination: URL(string: "https://dash.cloudflare.com/?to=/:account/r2/overview")!)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }
            Form {
                TextField("S3 API address", text: $address, prompt: Text("https://….r2.cloudflarestorage.com/my-bucket"))
                TextField("Bucket", text: $bucket, prompt: Text("only if it isn't in the address"))
                TextField("Access Key ID", text: $id)
                SecureField("Secret Access Key", text: $secret)
            }
            if !address.isEmpty && place == nil { words(StoreProblem.badAddress.localizedDescription + " Fill in the bucket if the address doesn't end with it.").foregroundStyle(.secondary) }
            Text("Move these").font(.headline)
            Choice(app: app, leaveOut: $leaveOut)
            if model.state.home == .folder { Toggle("Delete this Mac's files from iCloud Drive once all your Macs have moved", isOn: $tidy) }
            words("PassRat saves a copy of the vault on this Mac first and switches only after reading everything back. All of it is encrypted before it leaves this Mac, names and sites too.").foregroundStyle(.secondary)
            if !model.note.isEmpty { words(model.note).foregroundStyle(.red) }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Move") {
                    model.moveToCloud(place!, R2Key(id: id, secret: secret), leaveOut: leaveOut, tidy: tidy) { if $0 { secret = ""; close() } }
                }.keyboardShortcut(.defaultAction).disabled(place == nil || id.isEmpty || secret.isEmpty)
            }
        }.padding(20).frame(width: 520).disabled(model.busy).onAppear { leaveOut = model.state.leaveOut; model.note = "" }
    }
}

struct MoveFromCloudView: View {
    @ObservedObject var model: ShareModel
    let people: Bool
    let close: () -> Void
    @State private var toCloudDrive = ShareModel.usual != nil
    @State private var tidy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Move out of R2").font(.headline)
            Picker("Move to", selection: $toCloudDrive) {
                if ShareModel.usual != nil { Text("iCloud Drive, still shared with my Macs").tag(true) }
                Text("This Mac only").tag(false)
            }.pickerStyle(.radioGroup)
            if !toCloudDrive && !model.state.sharedWith.isEmpty { words("Your other Mac keeps its copy, but the two no longer share changes.").foregroundStyle(.orange) }
            if people { words("Devices with a serial key get no more changes, and one-time links stop working here.").foregroundStyle(.orange) }
            Toggle("Delete this Mac's files from the bucket\(toCloudDrive ? " once all your Macs have moved" : "")", isOn: $tidy)
            words("PassRat takes in the newest changes and saves a copy of the vault on this Mac first.").foregroundStyle(.secondary)
            if !model.note.isEmpty { words(model.note).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Move") { model.moveFromCloud(to: toCloudDrive ? ShareModel.usual : nil, tidy: tidy) { if $0 { close() } } }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 440).disabled(model.busy).onAppear { model.note = "" }
    }
}

private struct ReplaceKeyView: View {
    @ObservedObject var model: ShareModel
    let close: () -> Void
    @State private var id = ""
    @State private var secret = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Replace the key for \(model.state.bucket ?? "")").font(.headline)
            Form { TextField("Access Key ID", text: $id); SecureField("Secret Access Key", text: $secret) }
            if !model.note.isEmpty { words(model.note).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save") { model.replaceKey(R2Key(id: id, secret: secret)) { if $0 { close() } } }.keyboardShortcut(.defaultAction).disabled(id.isEmpty || secret.isEmpty)
            }
        }.padding(20).frame(width: 440).disabled(model.busy).onAppear { model.note = "" }
    }
}
