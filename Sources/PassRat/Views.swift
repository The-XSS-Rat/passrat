import LocalAuthentication
import PassRatCore
import SwiftUI

extension Notification.Name { static let vaultChanged = Notification.Name("vaultChanged") }

/// Asks for Touch ID or the Mac password before `work`, away from the main thread, then reports back on it.
func withApproval(_ reason: String, _ work: @escaping (LAContext) throws -> Void, done: @escaping (String?) -> Void) {
    let context = LAContext()
    context.localizedReason = reason
    Unlock.working.start()
    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { approved, _ in
        defer { Unlock.working.stop() }
        var problem: String?
        if approved {
            do { try work(context) } catch let error as PassRatError { problem = error.localizedDescription } catch let error as StoreProblem { problem = error.localizedDescription } catch { problem = "That did not work. Nothing was changed on this Mac." }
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
    @State var name = ""
    @State var noSite = false
    @State var password = ""
    @State var again = ""
    @State var shown = false
    @State private var problem = ""
    @FocusState private var focus: Field?
    private enum Field { case site, username }

    /// Both typed in one box, such as "me@example.com github.com".
    private var line: (username: String, place: String)? {
        guard !noSite else { return nil }
        return Origin.line(site) ?? (site.isEmpty && username.contains("@") ? Origin.line(username) : nil)
    }
    private var user: String { line?.username ?? username }

    /// Claude may be able to read plain text on this Mac, so the window it opens asks for the password twice and has no eye.
    static func ready(_ password: String, again: String, fromClaude: Bool) -> Bool { !password.isEmpty && (!fromClaude || password == again) }

    /// The address or name it is saved for, once that is usable.
    private var origin: String? { line?.place ?? (noSite ? Origin.named(name) : Origin.normalize(site)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if fromClaude { Text("Claude asked for this login. Check that \(noSite ? "the name" : "the site") is right before you type.").font(.callout).fixedSize(horizontal: false, vertical: true) }
            Form {
                Picker("For", selection: $noSite) { Text("A website").tag(false); Text("Something else").tag(true) }.pickerStyle(.segmented)
                if noSite { TextField("Name", text: $name, prompt: Text("Home Wi-Fi")) } else { TextField("Site", text: $site, prompt: Text("https://example.com, or: email example.com")).focused($focus, equals: .site) }
                TextField("Username", text: $username, prompt: Text("name or email")).focused($focus, equals: .username)
                if fromClaude {
                    SecureField("Password", text: $password)
                    SecureField("Password again", text: $again)
                } else { NewPasswordField(text: $password, shown: $shown) }
                GenerateButton { password = $0; again = $0 }
            }.onChange(of: focus) { split() }
            if fromClaude, !again.isEmpty, again != password { Text("The two passwords are not the same.").foregroundStyle(.red) }
            if let line { Text("Username: **\(line.username)**").font(.callout) }
            if let origin {
                Text(origin.hasPrefix("name:") ? "Saved as **\(origin.dropFirst(5))**. Never filled on a page. Use **Copy…** or **Show…** in PassRat." : "Will only ever be filled on **\(origin)**").font(.callout)
                if origin.contains("xn--") { Text("This address uses look-alike or foreign letters. Make sure it is the real site.").foregroundStyle(.red) }
                if vault.list().contains(where: { $0.site == origin && $0.username == user.trimmingCharacters(in: .whitespaces) }) {
                    Text("This replaces the password you saved before.").foregroundStyle(.orange)
                }
            } else if !(noSite ? name : site).isEmpty { Text((noSite ? PassRatError.badLoginName : .badSite).localizedDescription).foregroundStyle(.secondary) }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(origin == nil || !Self.ready(password, again: again, fromClaude: fromClaude))
            }
        }
        .padding(20).roomy()
    }

    /// Puts each half in its own box, once the person moves on.
    private func split() {
        guard let line else { return }
        username = line.username
        noSite = line.place.hasPrefix("name:")
        if noSite { name = String(line.place.dropFirst(5)); site = "" } else { site = line.place }
    }

    private func save() {
        do {
            guard let origin else { return }
            try vault.save(site: origin, username: user, password: password)
            password = ""; again = ""
            close()
        } catch { problem = error.localizedDescription }
    }
}

/// A box for a new password. It starts hidden, and the eye shows what is typed until the window closes.
struct NewPasswordField: View {
    @Binding var text: String
    @Binding var shown: Bool
    @FocusState private var typing: Bool

    var body: some View {
        LabeledContent("Password") {
            HStack {
                Group {
                    if shown { TextField("Password", text: $text).font(.body.monospaced()).autocorrectionDisabled() } else { SecureField("Password", text: $text) }
                }.labelsHidden().focused($typing).onChange(of: typing) { if typing { settle() } }
                Button { shown.toggle(); typing = false; DispatchQueue.main.async { typing = true } } label: { Image(systemName: shown ? "eye.slash" : "eye") }
                    .buttonStyle(.borderless).help(shown ? "Hide password" : "Show password").accessibilityLabel(shown ? "Hide password" : "Show password")
            }
        }
    }

    /// Goes on typing at the end instead of over everything, and keeps macOS from changing quotes, dashes or words.
    private func settle() {
        DispatchQueue.main.async {
            guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
            editor.isAutomaticQuoteSubstitutionEnabled = false; editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false; editor.isAutomaticSpellingCorrectionEnabled = false
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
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
    @State private var files = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(restoring ? "Type the passphrase of the backup, then pick the file. What you already have is kept as it is."
                 : "The backup holds all logins, sign-in codes, projects, secrets and files. Pick a passphrase of at least 14 characters. Anyone with the file and the passphrase can read everything in it, and PassRat can't recover a lost passphrase.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Passphrase", text: $passphrase)
            if !restoring { SecureField("Passphrase again", text: $again) }
            if !restoring && size > 0 { Toggle("Include files (\(Int64(size).formatted(.byteCount(style: .file))))", isOn: $files) }
            if !note.isEmpty { Text(note) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                Button(restoring ? "Choose Backup…" : "Save Backup…", action: go).keyboardShortcut(.defaultAction)
                    .disabled(busy || passphrase.count < 14 || (!restoring && passphrase != again))
            }
        }
        .padding(20).roomy()
    }

    private var size: Int { vault.projects.flatMap { vault.files(project: $0.id) }.reduce(0) { $0 + $1.size } }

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
        let secret = passphrase, files = files
        DispatchQueue.global().async {
            let result: String
            do {
                if restoring {
                    let count = try Backup.restore(Data(contentsOf: url), passphrase: secret, into: vault)
                    result = "Added \(count.added). Already there: \(count.skipped)."
                } else {
                    let context = LAContext()
                    context.localizedReason = "put everything you saved in a backup file"
                    let data = try Backup.export(vault, passphrase: secret, files: files, context: context)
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
