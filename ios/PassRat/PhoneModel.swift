import LocalAuthentication
import SwiftUI
import UniformTypeIdentifiers

/// The vault on this iPhone. It joins with a serial key made on a Mac and holds only what that Mac shares with it,
/// sealed to keys in this phone's own security chip. When that Mac allows it, changes made here go back to it, see `Changes.swift`.
final class PhoneModel: ObservableObject {
    @Published private(set) var logins: [Login] = []
    @Published private(set) var projects: [Project] = []
    @Published private(set) var codes: [CodeAccount] = []
    /// The mails in the Mac's sign-up inbox.
    @Published private(set) var mails: [Mail] = []
    @Published private(set) var state = Member.State.none
    /// What this iPhone may add. Nil when it can't change anything.
    @Published private(set) var edits: Edits?
    /// Changes the Mac hasn't taken yet, or refused.
    @Published private(set) var changes: [WaitingChange] = []
    @Published private(set) var unlocked = false
    @Published private(set) var busy = false
    /// Why the vault can't be opened at all.
    @Published private(set) var broken: String?
    @Published var note = ""
    /// Why the last sync didn't work.
    @Published private(set) var problem: String?

    private(set) var vault: Vault?
    private var member: Member?
    private let queue = DispatchQueue(label: "member")
    private var ticks = 0
    private var shouldAsk = true

    private static let directory = URL.applicationSupportDirectory.appendingPathComponent("PassRat")

    init() {
        open()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self else { return }
            ticks += 1
            if case .joining = state { sync() } else if ticks % (changes.contains { $0.refusal == nil } ? 3 : 10) == 0 { sync() } // sooner while the Mac still has to take something
        }
    }

    private func open() {
        do {
            // The security chip's keys work only on this iPhone, so a backup of the vault would be of no use.
            var directory = Self.directory, values = URLResourceValues()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            let vault = try Vault.openOnThisMac(directory: directory)
            self.vault = vault
            member = Member(directory: directory, vault: vault, syncKey: try Sharing.chipKey(directory: directory), tokens: PhoneKeychain(), files: false) {
                WorkerLine(base: Self.address($0), agent: "PassRat-iPhone")
            }
            vault.changed = { [weak self] in DispatchQueue.main.async { self?.refresh() } }
            broken = nil
        } catch { broken = Self.words(error) }
        refresh()
    }

    private static func address(_ host: String) -> URL {
        #if DEBUG && targetEnvironment(simulator)
        // Tests run the Worker on the Mac. A build for a real iPhone doesn't have this.
        if let test = ProcessInfo.processInfo.environment["PASSRAT_TEST_WORKER"].flatMap(URL.init(string:)) { return test }
        #endif
        // `Serial` accepts only a plain host name.
        return URL(string: "https://\(host)")!
    }

    private func refresh() {
        logins = vault?.list() ?? []
        projects = vault?.projects ?? []
        codes = vault?.codes ?? []
        edits = vault?.edits; changes = vault?.waitingChanges ?? []
        mails = member?.mails ?? []
        if let now = member?.state, now != state { state = now }
    }

    // MARK: Lock

    func unlock() {
        // Also seals waiting changes for a Mac that was added since, while there is approval for it.
        approve("open PassRat") { [vault] in try? vault?.resealChanges(context: $0) } done: { [weak self] in self?.unlocked = $0 }
    }
    /// Asks by itself each time the app opens. Only once, because the app also becomes active again after a refused Face ID.
    func unlockOnce() {
        guard shouldAsk, !unlocked, broken == nil else { return }
        shouldAsk = false
        unlock()
    }
    func lock() { unlocked = false; shouldAsk = true; note = "" }

    /// Asks for Face ID or the passcode. The security chip asks for the same proof before it opens anything.
    func approve(_ reason: String, _ work: @escaping (LAContext) throws -> Void, done: @escaping (Bool) -> Void = { _ in }) {
        let context = LAContext()
        note = ""
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { [weak self] approved, _ in
            var problem = approved ? "" : "That was not approved."
            if approved { do { try work(context) } catch { problem = Self.words(error) } }
            context.invalidate()
            DispatchQueue.main.async { self?.note = problem; self?.refresh(); done(problem.isEmpty) }
        }
    }

    // MARK: Changes

    /// Keeps the change here and sends it as soon as there is internet. The Mac takes it when PassRat is open there.
    func change(_ reason: String, _ work: @escaping (Vault) throws -> Void, done: @escaping () -> Void = {}) {
        guard let vault else { return }
        approve(reason) { _ in try work(vault) } done: { [weak self] in if $0 { self?.sync(); done() } }
    }
    /// Only takes a refused one off the list.
    func dismiss(_ change: WaitingChange) { try? vault?.forgetChange(id: change.id); refresh() }

    // MARK: Sync

    func sync() {
        guard let member else { return }
        queue.async { [weak self] in
            // Without a serial key there is nothing to fetch, and the reason why it stopped stays on the screen.
            guard member.state != .none, member.state != .cutOff else { return }
            var problem: String?
            do { try member.sync() } catch { problem = Self.words(error) }
            DispatchQueue.main.async { self?.problem = problem; self?.refresh() }
        }
    }

    func join(_ serial: String) {
        guard let member else { return }
        busy = true; note = ""; problem = nil
        queue.async { [weak self] in
            var problem = ""
            do { try member.join(serial) } catch { problem = Self.words(error) }
            DispatchQueue.main.async { self?.busy = false; self?.note = problem; self?.refresh() }
        }
    }

    /// Takes everything off this iPhone, its keys included. The Mac keeps everything.
    func erase() {
        guard !busy else { return }
        busy = true
        approve("erase PassRat on this iPhone") { [self] _ in
            try member?.leave()
            try FileManager.default.removeItem(at: Self.directory)
        } done: { [weak self] worked in
            self?.busy = false
            if worked { self?.open() }
        }
    }

    // MARK: Values

    /// Other devices don't get it through Universal Clipboard, and iOS drops it after 45 seconds.
    static func copy(_ value: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: value]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(45)])
    }

    /// The shared code was written for Macs.
    static func words(_ error: Error) -> String {
        guard error is PassRatError || error is MemberProblem else { return "That did not work." }
        return error.localizedDescription.replacingOccurrences(of: "this Mac's", with: "this iPhone's").replacingOccurrences(of: "this Mac", with: "this iPhone")
    }
}

/// The token for the Worker. It never leaves this iPhone and isn't in a backup.
struct PhoneKeychain: TokenPlace {
    private let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "PassRat.member", kSecAttrAccount: "token"]

    func save(_ token: String) throws {
        delete()
        let item = query.merging([kSecValueData: Data(token.utf8), kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]) { $1 }
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw MemberProblem.keychain }
    }
    func delete() { SecItemDelete(query as CFDictionary) }
    func load() throws -> String? {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw MemberProblem.keychain }
        return String(decoding: data, as: UTF8.self)
    }
}
