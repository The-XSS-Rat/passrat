import AppKit
import PassRatCore
import SwiftUI

/// The key that opens the mails of the sign-up inbox, in this Mac's login Keychain. Only PassRat can read it without macOS asking.
enum MailKeychain {
    /// Test copies use another name, so they never touch the real key.
    private static let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: (Bundle.main.bundleIdentifier ?? "PassRat") + ".mail", kSecAttrAccount: "key"]
    static func save(_ key: Data) throws {
        var status = Surroundings.keychain.update(query as CFDictionary, [kSecValueData: key] as CFDictionary)
        if status == errSecItemNotFound { status = Surroundings.keychain.add(query.and([kSecValueData: key, kSecAttrLabel: "PassRat sign-up inbox"]) as CFDictionary, nil) }
        guard status == errSecSuccess else { throw StoreProblem.keychain }
    }
    static func load() -> Data? {
        var found: CFTypeRef?
        guard Surroundings.keychain.find(query.and([kSecReturnData: true]) as CFDictionary, &found) == errSecSuccess else { return nil }
        return found as? Data
    }
    static func delete() { _ = Surroundings.keychain.delete(query as CFDictionary) }
}

/// The mails as the page shows them. The bucket is only used away from the main thread.
final class MailboxModel: ObservableObject {
    @Published private(set) var mails: [Mail] = []
    @Published private(set) var busy = false
    /// How often the person was asked to approve a tick.
    @Published private(set) var asked = 0
    private let app: AppModel
    init(_ app: AppModel) { self.app = app }

    func refresh() { run { try $0.mails(store: $1()) } }
    func delete(_ mail: Mail) { run { let store = try $1(); try $0.delete(id: mail.id, store: store); return try $0.mails(store: store) } }
    func turnOff() { run { try $0.turnOff(store: $1); return [] } }

    /// Giving access needs Touch ID, and taking it away works at once.
    func set(_ project: Project, _ on: Bool, _ mailbox: Mailbox) {
        guard on else { return app.attempt { try mailbox.setProjects(mailbox.projects.subtracting([project.id])) } }
        app.note = ""
        withApproval("let agents that may use \(project.name) read the sign-up inbox", { _ in try mailbox.setProjects(mailbox.projects.union([project.id])) }) { [self] in
            app.note = $0 ?? ""; app.reload(); asked += 1
        }
    }

    private func run(_ work: @escaping (Mailbox, () throws -> SyncStore) throws -> [Mail]) {
        guard let mailbox = app.service.mailbox, mailbox.isOn else { return }
        busy = true; app.note = ""
        DispatchQueue.global().async { [self] in
            let result = Result { try work(mailbox, app.service.mailPlace) }
            DispatchQueue.main.async { [self] in
                busy = false
                switch result {
                case .success(let found): mails = found
                case .failure(let error): app.note = (error as? LocalizedError)?.errorDescription ?? "That did not work."
                }
                // Turning off can go wrong in the bucket, but this Mac is off then.
                if !mailbox.isOn { mails = [] }
                app.reload()
            }
        }
    }
}

/// The inbox for accounts that agents make. The mails are plain text: nothing in them loads or opens. A Mac that has no inbox
/// of its own and joined another one with a serial key shows the mails of that one, and can't change anything there. It still
/// offers an inbox of its own when it can have one.
struct MailboxView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var share: ShareModel
    @ObservedObject var join: JoinModel
    @StateObject private var inbox: MailboxModel
    @State private var leaving = false

    static let warning = "Use this only for lab and test accounts. Whoever can read this inbox can reset the password of every account registered with it."

    init(model: AppModel, share: ShareModel, join: JoinModel) { self.model = model; self.share = share; self.join = join; _inbox = StateObject(wrappedValue: MailboxModel(model)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let mailbox = model.service.mailbox, mailbox.isOn {
                VStack(alignment: .leading, spacing: 10) {
                    words("Agents can make accounts with registers@hackxpert.com or registers@thexssrat.com and read the mails that come in. An address such as registers+shop1@hackxpert.com works too, so each account can have its own.").textSelection(.enabled)
                    words(Self.warning).foregroundStyle(.orange)
                    Text("Agents with access to these projects may read all of it, without asking:")
                    if model.projects.isEmpty { words("Make a project under Projects first.").foregroundStyle(.secondary) } else {
                        ScrollView { VStack(alignment: .leading, spacing: 6) { ForEach(model.projects) { box($0, mailbox) } }.frame(maxWidth: .infinity, alignment: .leading) }.frame(height: min(CGFloat(model.projects.count) * 26 + 8, 140))
                    }
                    words(readers(mailbox.readers.count)).foregroundStyle(.secondary)
                    if model.vault.mailReadersLeftOut > 0 { words("Only \(Mailbox.mostReaders) devices can read along, so \(model.vault.mailReadersLeftOut) can't. Turn it off for others to make room.").foregroundStyle(.orange) }
                    HStack {
                        Button("Refresh") { inbox.refresh() }
                        if inbox.busy { ProgressView().controlSize(.small) }
                        Spacer()
                        Button("Turn Off…") { leaving = true }
                    }.disabled(inbox.busy)
                }.padding(12)
                Divider()
                if inbox.mails.isEmpty { Empty(title: "No mails", text: "New mails show up here after Refresh. They go after 30 days.", icon: Section.mailbox.icon) } else {
                    List(inbox.mails) { mail in
                        HStack(alignment: .top) { row(mail); Button("Delete") { inbox.delete(mail) }.disabled(inbox.busy) }
                    }
                }
            } else if join.state == .joined {
                VStack(alignment: .leading, spacing: 10) {
                    words("These mails come from the sign-up inbox of the Mac that shares with this one. You can only read them here.")
                    words(Self.warning).foregroundStyle(.orange)
                    if share.state.home == .cloud && share.worker != nil {
                        Divider()
                        words("This Mac can also have a sign-up inbox of its own. The mails of the other Mac then no longer show here.")
                        turnOn
                    }
                }.padding(12)
                Divider()
                if join.mails.isEmpty { Empty(title: "No mails yet", text: "New ones appear while PassRat is open, if that Mac has the inbox on and lets this Mac read it.", icon: Section.mailbox.icon) } else { List(join.mails) { row($0) } }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    words("Agents can make accounts for you in your labs, and read the code or link a site mails to them. Those mails come in here, encrypted for this Mac.")
                    words(Self.warning).foregroundStyle(.orange)
                    words("It needs the vault in R2 and the PassRat Worker, with Email Routing set up for it. The README has the steps.").foregroundStyle(.secondary)
                    turnOn
                }.padding(16)
            }
        }
        .onAppear { inbox.refresh() }
        .alert("Turn off the sign-up inbox?", isPresented: $leaving) {
            Button("Turn Off", role: .destructive) { inbox.turnOff() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("All mails in it are deleted, no new ones come in, and no agent can read it any more. On devices they disappear the next time each one syncs. This also turns it off for another Mac that uses it. This can't be undone.") }
    }

    @ViewBuilder private var turnOn: some View {
        words("Every device with a serial key can read it too, also one you add later. You can turn that off for each one under Devices, with Edit, once the inbox is on.").foregroundStyle(.orange)
        Button("Turn On…") { model.approve("turn on the sign-up inbox") { [service = model.service] _ in try service.mailbox?.turnOn(store: service.mailPlace(), readers: service.vault.mailReaders) } }
    }

    /// A press ticks the box before the person approved. It is made anew after each answer, so it never stays ticked after a no.
    private func box(_ project: Project, _ mailbox: Mailbox) -> some View {
        Toggle(project.name, isOn: Binding(get: { mailbox.projects.contains(project.id) }, set: { inbox.set(project, $0, mailbox) })).id("\(project.id) \(inbox.asked)")
    }

    private func readers(_ count: Int) -> String {
        count == 0 ? "No device with a serial key reads along." : "\(count) \(count == 1 ? "device with a serial key reads" : "devices with a serial key read") along. Choose which under Devices, with Edit."
    }

    /// `verbatim`, so nothing in a mail turns into a link or other markup.
    private func row(_ mail: Mail) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: mail.subject.isEmpty ? "No subject" : mail.subject).font(.headline)
                Text(verbatim: "From \(mail.from) to \(mail.to), \(mail.at.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                Text(verbatim: mail.text)
                if !mail.links.isEmpty { Text(verbatim: "Links:\n" + mail.links.joined(separator: "\n")).font(.caption) }
                if !mail.attachments.isEmpty { Text(verbatim: "Attachments, not kept: " + mail.attachments.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary) }
            }.textSelection(.enabled)
            Spacer()
        }.padding(.vertical, 4)
    }
}
