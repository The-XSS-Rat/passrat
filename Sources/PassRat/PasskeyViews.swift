import PassRatCore
import SwiftUI

/// What the person sees when a site in Chrome wants to save or use a passkey.
struct PasskeyQuestion {
    enum Kind { case save, use, already }
    let kind: Kind
    let page: String, site: String, username: String
    let choices: [Passkey]
}
enum PasskeyChoice: Equatable { case yes(String?), another, cancel }

extension Service {
    /// Only for Chrome with PassRat's own extension. Every use asks Touch ID, because the site is told that the person was there.
    func passkey(_ request: Request, fromChrome: Bool) -> Reply {
        guard fromChrome, let ask = request.passkey, let page = request.site.flatMap(Origin.ofPage), WebAuthn.mayUse(ask.site, page: page) else { return Reply(ok: false, message: "", code: "none") }
        let saving = request.action == "passkeyCreate", fits = vault.passkeys(for: ask, page: page)
        if !saving && fits.isEmpty { return Reply(ok: false, message: "", code: "none") }
        // The site gives the ones this account has. Without any, there is nothing it already has.
        let already = saving && ask.credentials?.isEmpty == false && !fits.isEmpty
        let username = saving ? clean(ask.username, 200) : ""
        var id = request.id
        if saving || id == nil {
            let question = PasskeyQuestion(kind: already ? .already : saving ? .save : .use, page: page, site: ask.site, username: username, choices: saving ? [] : fits)
            switch askPasskey?(question) ?? .cancel {
            case .another: return Reply(ok: false, message: "", code: "another")
            case .cancel: return Reply(ok: false, message: "", code: "cancelled")
            case .yes(let chosen): id = chosen
            }
            if already { return Reply(ok: false, message: "", code: "exists") }
        }
        let who = saving ? username : fits.first { $0.id == id }?.username ?? ""
        let words = "\(saving ? "save a passkey" : "sign in")\(who.isEmpty ? "" : " \(saving ? "for" : "as") \(who)") \(saving ? "on" : "to") \(ask.site)"
        do {
            let answer = try unlock.with(words, fresh: true) { context in
                saving ? try vault.makePasskey(ask, page: page) : try vault.usePasskey(id: id ?? "", ask, page: page, context: context)
            }
            log.add(Activity(agent: "Chrome", what: "\(saving ? "Saved a passkey" : "Signed in with a passkey")\(who.isEmpty ? "" : " as \(who)") on \(ask.site)", ok: true))
            return Reply(ok: true, message: "", passkey: answer)
        } catch {
            log.add(Activity(agent: "Chrome", what: "Passkey on \(ask.site) not \(saving ? "saved" : "used")", ok: false))
            return Reply(ok: false, message: "", code: "cancelled")
        }
    }
}

struct PasskeyView: View {
    let question: PasskeyQuestion
    let answer: (PasskeyChoice) -> Void
    @State private var chosen = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: "person.badge.key.fill").font(.headline)
            Text(question.page).foregroundStyle(.secondary).textSelection(.enabled)
            switch question.kind {
            case .save:
                if !question.username.isEmpty { Text("Account: \(question.username)") }
                words("You then sign in there with Touch ID instead of a password.").foregroundStyle(.secondary)
            case .already: words("PassRat already has a passkey for this account, so it doesn't need another one.").foregroundStyle(.secondary)
            case .use:
                Picker("Account", selection: $chosen) {
                    ForEach(question.choices) { Text("\($0.username.isEmpty ? "No name" : $0.username), saved \($0.savedAt.formatted(date: .abbreviated, time: .omitted))").tag($0.id) }
                }.pickerStyle(.radioGroup).labelsHidden()
            }
            HStack {
                Button("Another Way") { answer(.another) }.help("Use Chrome, iCloud Keychain, a phone or a security key")
                Spacer()
                if question.kind != .already { Button("Cancel") { answer(.cancel) }.keyboardShortcut(.cancelAction) }
                Button(question.kind == .already ? "OK" : question.kind == .save ? "Save…" : "Sign In…") { answer(.yes(question.kind == .use ? chosen : nil)) }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 440).onAppear { chosen = question.choices.first?.id ?? "" }
    }

    private var title: String {
        switch question.kind {
        case .save: return "Save a passkey for \(question.site)?"
        case .use: return "Sign in to \(question.site) with a passkey?"
        case .already: return "You already have a passkey for \(question.site)"
        }
    }
}
