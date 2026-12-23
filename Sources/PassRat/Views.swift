import LocalAuthentication
import PassRatCore
import SwiftUI

extension Notification.Name { static let vaultChanged = Notification.Name("vaultChanged") }

/// Asks for Touch ID or the Mac password before `work`, away from the main thread, then reports back on it.
func withApproval(_ reason: String, _ work: @escaping (LAContext) throws -> Void, done: @escaping (String?) -> Void) {
    let context = LAContext()
    context.localizedReason = reason
    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { approved, _ in
        var problem: String?
        if approved {
            do { try work(context) } catch let error as PassRatError { problem = error.localizedDescription } catch { problem = "That did not work. Nothing was changed on this Mac." }
        } else { problem = PassRatError.notApproved.localizedDescription }
        context.invalidate()
        DispatchQueue.main.async { done(problem) }
    }
}

struct EntryView: View {
    let vault: Vault
    let fromClaude: Bool
    let close: () -> Void
    @State var site: String
    @State var username: String
    @State private var password = ""
    @State private var problem = ""

    private var origin: String? { Origin.normalize(site) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if fromClaude { Text("Claude asked for this login. Check that the site is right before you type.").font(.callout).fixedSize(horizontal: false, vertical: true) }
            Form {
                TextField("Site", text: $site, prompt: Text("https://example.com"))
                TextField("Username", text: $username, prompt: Text("name or email"))
                SecureField("Password", text: $password)
            }
            if let origin {
                Text("Will only ever be filled on **\(origin)**").font(.callout)
                if origin.contains("xn--") { Text("This address uses look-alike or foreign letters. Make sure it is the real site.").foregroundStyle(.red) }
                if vault.list().contains(where: { $0.site == origin && $0.username == username.trimmingCharacters(in: .whitespaces) }) {
                    Text("This replaces the password you saved before.").foregroundStyle(.orange)
                }
            } else if !site.isEmpty { Text(PassRatError.badSite.localizedDescription).foregroundStyle(.secondary) }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(origin == nil || password.isEmpty)
            }
        }
        .padding(20).frame(width: 440)
    }

    private func save() {
        do {
            try vault.save(site: site, username: username, password: password)
            password = ""
            close()
        } catch { problem = error.localizedDescription }
    }
}

struct ListView: View {
    let vault: Vault
    let add: () -> Void
    @State private var logins: [Login] = []
    @State private var doomed: Login?
    @State private var problem = ""

    var body: some View {
        VStack(alignment: .leading) {
            if logins.isEmpty { Text("No logins yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) } else {
                List(logins) { login in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(login.site)
                            Text(login.username.isEmpty ? "No username" : login.username).foregroundStyle(.secondary)
                            if let version = login.version { Text("Two passwords exist. This one was \(version).").font(.caption).foregroundStyle(.orange) }
                            if !login.ready { Text("Waiting for approval on your other Mac.").font(.caption).foregroundStyle(.orange) }
                        }
                        Spacer()
                        if login.version == nil { Button("Delete…") { doomed = login } } else if login.ready {
                            Button("Keep This One…") { keep(login) }
                        }
                    }
                }
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red).padding(.horizontal) }
            HStack { Spacer(); Button("Add Login…", action: add) }.padding()
        }
        .frame(minWidth: 460, minHeight: 320)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: .vaultChanged)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in reload() }
        .alert("Delete this login?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed) { login in
            Button("Delete", role: .destructive) {
                do { try vault.delete(id: login.id) } catch { problem = error.localizedDescription }
                reload()
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\($0.username) on \($0.site). This can't be undone.") }
    }

    private func reload() { logins = vault.list() }

    private func keep(_ login: Login) {
        withApproval("keep this password for \(login.site) and drop the other one", { try vault.keep(id: login.id, context: $0) }) { problem = $0 ?? ""; reload() }
    }
}

struct SharingView: View {
    let vault: Vault
    let sharing: Sharing
    @State private var state = Sharing.State()
    @State private var macs: [Mac] = []
    @State private var typed = ""
    @State private var showCode = false
    @State private var stopping = false
    @State private var busy = false
    @State private var note = ""
    @State private var folder = SharingView.usual

    private static var usual: URL? {
        let cloud = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        return FileManager.default.fileExists(atPath: cloud.path) ? cloud.appendingPathComponent("PassRat") : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if state.isOn { on } else { off }
            if let problem = state.problem { words(problem).foregroundStyle(.red) }
            if !note.isEmpty { words(note) }
            if busy { ProgressView().controlSize(.small) }
        }
        .padding(20).frame(width: 460)
        .disabled(busy)
        .onAppear(perform: refresh)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in refresh() }
        .alert("Stop sharing on this Mac?", isPresented: $stopping) {
            Button("Stop Sharing", role: .destructive) { run { try sharing.stop() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This Mac keeps the logins it can open. Later changes no longer reach the other Mac.") }
    }

    private func words(_ text: String) -> some View { Text(text).fixedSize(horizontal: false, vertical: true) }

    @ViewBuilder private var off: some View {
        words("Use the same logins on all your Macs. They sync as encrypted files in a folder both Macs can see. Only Macs you approve can open the passwords.")
        HStack {
            Text("Folder: \(folder.map(Self.short) ?? "none chosen")").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Choose…", action: choose)
        }
        Divider()
        Text("First Mac").font(.headline)
        Button("Start Sharing") { run { _ = try sharing.start(in: folder!) } after: { showCode = true } }.disabled(folder == nil)
        Divider()
        Text("Second Mac").font(.headline)
        HStack {
            TextField("Code", text: $typed, prompt: Text("Code from the first Mac")).font(.body.monospaced()).labelsHidden()
            Button("Join…") {
                approve("share this Mac's saved passwords with your other Mac") { try sharing.join(typed, in: folder!, context: $0) } after: {
                    typed = ""; note = "Joined. Now approve this Mac on the other one."
                }
            }.disabled(folder == nil || typed.isEmpty)
        }
    }

    @ViewBuilder private var on: some View {
        ForEach(state.pending) { mac in
            HStack {
                words("\(mac.name) wants to share this vault. Approve it only if you just typed the code there.")
                Spacer()
                Button("Approve…") { approve("let \(mac.name) open your saved passwords") { try sharing.approve(mac, context: $0) } after: { note = "\(mac.name) is approved." } }
            }
        }
        words(macs.isEmpty ? "Sharing is on. No other Mac has joined yet." : "Shared with \(macs.map(\.name).joined(separator: ", ")).").font(.headline)
        Text("Folder: \(Self.short(URL(fileURLWithPath: state.folder ?? "")))").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        if showCode, let code = state.code {
            words("On your other Mac, open PassRat, choose Share Between Macs… and type this code:")
            Text(code).font(.title3.monospaced()).textSelection(.enabled)
            words("Keep it to yourself. Don't paste it into a chat.").foregroundStyle(.secondary)
        }
        HStack {
            Button(showCode ? "Hide Code" : "Show Code") { showCode.toggle() }
            Spacer()
            Button("Stop Sharing…") { stopping = true }
        }
    }

    private static func short(_ url: URL) -> String {
        url.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
            .replacingOccurrences(of: "~/Library/Mobile Documents/com~apple~CloudDocs", with: "iCloud Drive")
    }

    private func refresh() { state = sharing.state; macs = vault.macs }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = url.lastPathComponent == "PassRat" ? url : url.appendingPathComponent("PassRat")
    }

    private func finish(_ problem: String?, _ after: () -> Void) {
        busy = false; note = problem ?? ""
        if problem == nil { after() }
        refresh()
    }

    private func approve(_ reason: String, _ work: @escaping (LAContext) throws -> Void, after: @escaping () -> Void) {
        busy = true; note = ""
        withApproval(reason, work) { finish($0, after) }
    }

    private func run(_ work: @escaping () throws -> Void, after: @escaping () -> Void = {}) {
        busy = true; note = ""
        DispatchQueue.global().async {
            var problem: String?
            do { try work() } catch { problem = "PassRat can't use that folder." }
            DispatchQueue.main.async { finish(problem, after) }
        }
    }
}

struct NoticeView: View {
    let title: String
    let text: String
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text(text).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("OK", action: close).keyboardShortcut(.defaultAction) }
        }
        .padding(20).frame(width: 360)
    }
}

struct BackupView: View {
    let vault: Vault
    let restoring: Bool
    let close: () -> Void
    @State private var passphrase = ""
    @State private var again = ""
    @State private var note = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(restoring ? "Type the passphrase of the backup, then pick the file. Logins you already have are kept as they are."
                 : "Pick a passphrase of at least 14 characters. Anyone with the file and the passphrase can read every password, and PassRat can't recover a lost passphrase.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Passphrase", text: $passphrase)
            if !restoring { SecureField("Passphrase again", text: $again) }
            if !note.isEmpty { Text(note) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                Button(restoring ? "Choose Backup…" : "Save Backup…", action: go).keyboardShortcut(.defaultAction)
                    .disabled(busy || passphrase.count < 14 || (!restoring && passphrase != again))
            }
        }
        .padding(20).frame(width: 440)
    }

    private func go() {
        let url: URL?
        if restoring {
            let panel = NSOpenPanel()
            url = panel.runModal() == .OK ? panel.url : nil
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "PassRat backup.passrat"
            url = panel.runModal() == .OK ? panel.url : nil
        }
        guard let url else { return }
        busy = true
        let secret = passphrase
        DispatchQueue.global().async {
            let result: String
            do {
                if restoring {
                    let count = try Backup.restore(Data(contentsOf: url), passphrase: secret, into: vault)
                    result = "Added \(count.added). Already there: \(count.skipped)."
                } else {
                    let context = LAContext()
                    context.localizedReason = "put every saved password in a backup file"
                    let data = try Backup.export(vault, passphrase: secret, context: context)
                    context.invalidate()
                    try data.write(to: url, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                    result = "Backup saved."
                }
            } catch let error as PassRatError { result = error.localizedDescription } catch { result = "That did not work, or it was not approved." }
            DispatchQueue.main.async { busy = false; note = result; passphrase = ""; again = "" }
        }
    }
}
