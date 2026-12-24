import LocalAuthentication
import SwiftUI
import UniformTypeIdentifiers

/// The vault on this iPhone. It uses the same code and files as the Mac app: to the Macs, this phone is one more
/// approved device, with its own keys in its own security chip.
final class PhoneModel: ObservableObject {
    @Published private(set) var logins: [Login] = []
    @Published private(set) var projects: [Project] = []
    @Published private(set) var state = Sharing.State()
    @Published private(set) var unlocked = false
    @Published private(set) var busy = false
    /// Why the vault can't be opened at all.
    @Published private(set) var broken: String?
    @Published var note = ""

    private(set) var vault: Vault?
    private var sharing: Sharing?
    private let queue = DispatchQueue(label: "sharing")
    private var ticks = 0
    private var shouldAsk = true

    private static let directory = URL.applicationSupportDirectory.appendingPathComponent("PassRat")

    init() {
        open()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self else { return }
            ticks += 1
            if state.looking || !state.waitingFor.isEmpty || ticks % 10 == 0 { sync() }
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
            sharing = try Sharing.openOnThisMac(vault: vault, directory: directory, openCloud: PhoneKeychain.open)
            vault.changed = { [weak self] in DispatchQueue.main.async { self?.refresh() } }
            broken = nil
        } catch { broken = Self.words(error) }
        refresh()
    }

    private func refresh() {
        logins = vault?.list() ?? []
        projects = vault?.projects ?? []
        if let now = sharing?.state, now != state { state = now }
    }

    // MARK: Lock

    func unlock() {
        approve("open PassRat") { _ in } done: { [weak self] in self?.unlocked = $0 }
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

    // MARK: Sync

    func sync() {
        guard let sharing, sharing.state.isOn else { return }
        queue.async { [weak self] in sharing.sync(); DispatchQueue.main.async { self?.refresh() } }
    }

    func connect(_ place: R2Place, _ key: R2Key, done: @escaping (Bool) -> Void) {
        guard let sharing else { return }
        run(done) {
            try PhoneKeychain.save(key, for: place)
            do { _ = try sharing.moveToCloud(place, store: R2Store(place: place, key: key), leaveOut: [], tidy: false) } catch {
                PhoneKeychain.delete(place)
                throw error
            }
        }
    }

    func lookAgain() {
        guard let sharing else { return }
        // With a place set up already, the folder isn't used.
        run { try sharing.share(in: Self.directory) }
    }

    func allow(_ found: Sharing.Found) {
        guard let sharing else { return }
        busy = true
        approve("share the vault with your Mac. Both should show \(found.number)") { try sharing.approve(found, context: $0) } done: { [weak self] _ in self?.busy = false }
    }

    /// Takes the vault off this iPhone. The Macs and the bucket keep theirs.
    func erase() {
        guard !busy else { return }
        busy = true
        approve("erase the vault on this iPhone") { [self] _ in
            let place = sharing?.place
            try sharing?.stop()
            if let place { PhoneKeychain.delete(place) }
            try FileManager.default.removeItem(at: Self.directory)
        } done: { [weak self] worked in
            self?.busy = false
            if worked { self?.open() }
        }
    }

    private func run(_ done: @escaping (Bool) -> Void = { _ in }, _ work: @escaping () throws -> Void) {
        busy = true; note = ""
        queue.async { [weak self] in
            var problem = ""
            do { try work() } catch { problem = Self.words(error) }
            DispatchQueue.main.async { self?.busy = false; self?.note = problem; self?.refresh(); done(problem.isEmpty) }
        }
    }

    // MARK: Logins

    func save(site: String, username: String, password: String) -> Bool {
        do { try vault?.save(site: site, username: username, password: password) } catch { note = Self.words(error); return false }
        refresh(); sync()
        return true
    }

    func delete(_ login: Login) {
        approve("delete the login for \(login.title) on all your devices") { [self] _ in try vault?.delete(id: login.id) } done: { [weak self] _ in self?.sync() }
    }

    /// Other devices don't get it through Universal Clipboard, and iOS drops it after 45 seconds.
    static func copy(_ value: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: value]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(45)])
    }

    /// The shared code was written for Macs.
    static func words(_ error: Error) -> String {
        guard error is PassRatError || error is StoreProblem else { return "That did not work." }
        return error.localizedDescription.replacingOccurrences(of: "this Mac's", with: "this iPhone's").replacingOccurrences(of: "this Mac", with: "this iPhone")
            .replacingOccurrences(of: " under Storage", with: " under Sync")
    }
}

/// The key for the bucket. It never leaves this iPhone and isn't in a backup.
enum PhoneKeychain {
    private static func query(_ place: R2Place) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "PassRat.r2", kSecAttrAccount: "\(place.endpoint.host ?? "")/\(place.bucket)"]
    }
    static func save(_ key: R2Key, for place: R2Place) throws {
        delete(place)
        let item = query(place).merging([kSecValueData: try JSONEncoder().encode(key), kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]) { $1 }
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw StoreProblem.keychain }
    }
    static func delete(_ place: R2Place) { SecItemDelete(query(place) as CFDictionary) }
    static func open(_ place: R2Place) throws -> SyncStore {
        var found: CFTypeRef?
        guard SecItemCopyMatching(query(place).merging([kSecReturnData: true]) { $1 } as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data, let key = try? JSONDecoder().decode(R2Key.self, from: data) else { throw StoreProblem.noKey }
        return R2Store(place: place, key: key)
    }
}
