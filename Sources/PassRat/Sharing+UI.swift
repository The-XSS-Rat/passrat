import LocalAuthentication
import PassRatCore
import SwiftUI

/// Sharing as the windows see it. Syncing happens on its own queue.
final class ShareModel: ObservableObject {
    @Published private(set) var state: Sharing.State
    @Published var note = ""
    @Published private(set) var busy = false
    @Published private(set) var worker: String?
    @Published private(set) var links: [SentLink] = []
    /// Called when another Mac or a PC shows up, so the window can come to the front.
    var wantsAttention: ((Section) -> Void)?

    /// Phones that get alerts. Nothing when their file can't be read.
    var phones: PhoneModel?
    /// A device or Mac shows a number and waits for the person.
    var isAsking: Bool { !state.found.isEmpty || state.serials.contains { $0.number != nil } }
    func placeForPhones() throws -> (store: SyncStore, host: String) { try sharing.placeForPhones() }

    private let sharing: Sharing
    private let queue = DispatchQueue(label: "sharing")
    private var asked: Set<String> = []
    private var ticks = 0

    init(_ sharing: Sharing) {
        self.sharing = sharing
        state = sharing.state; worker = sharing.worker
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// iCloud Drive, when it's on for this Mac.
    static var usual: URL? {
        let cloud = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        return FileManager.default.ubiquityIdentityToken != nil || FileManager.default.fileExists(atPath: cloud.path) ? cloud.appendingPathComponent("PassRat") : nil
    }

    private func tick() {
        ticks += 1
        // R2 counts requests, so it is asked every 30 seconds instead of every 15.
        if state.looking || state.serials.contains(where: \.used) || ticks % (state.home == .cloud ? 10 : 5) == 0 { sync() }
    }

    func sync() {
        guard sharing.state.isOn else { return }
        queue.async { [weak self] in self?.sharing.sync(); DispatchQueue.main.async { self?.refresh() } }
    }

    private func refresh() {
        if state != sharing.state { state = sharing.state }
        // The person just clicked Share on both Macs, so the approval can follow by itself, once.
        if !busy, let found = state.found.first(where: { !asked.contains($0.id) }) {
            asked.insert(found.id)
            wantsAttention?(.storage)
            allow(found)
        }
        // A PC only gets the person's attention. They compare the number first.
        for serial in state.serials where serial.number != nil && asked.insert(serial.id + serial.number!).inserted { wantsAttention?(.people) }
    }

    func share(in folder: URL?) { run("PassRat can't use that folder.") { [sharing] in try sharing.share(in: folder); return "" } }
    func remove(_ mac: Mac) {
        run("That Mac is removed here, but its files couldn't be deleted yet. PassRat tries again by itself.") { [sharing] in try sharing.remove(mac: mac.id); return "\(mac.name == "Mac" ? "The Mac" : mac.name) is removed." }
    }
    func stop() { run("That did not work. Sharing may still be on.") { [sharing] in try sharing.stop(); return "" } }

    // MARK: Moving

    /// The key goes to the Keychain only after it worked, and everything was read back from the bucket.
    func moveToCloud(_ place: R2Place, _ key: R2Key, leaveOut: Set<String>, tidy: Bool, done: @escaping (Bool) -> Void) {
        run("That did not work. Nothing was switched, and your vault is still where it was.", done) { [sharing] in
            // Before the switch, so a Keychain that says no leaves everything as it was.
            let before = R2Keychain.load(place)
            try R2Keychain.save(key, for: place)
            do {
                let report = try sharing.moveToCloud(place, store: R2Store(place: place, key: key), leaveOut: leaveOut, tidy: tidy)
                return "Done. \(report.logins) logins, \(report.projects) projects, \(report.secrets) secrets and \(report.files) files are in R2, and PassRat read them back to check."
            } catch {
                if let before { try? R2Keychain.save(before, for: place) } else { R2Keychain.delete(place) }
                throw error
            }
        }
    }

    func moveFromCloud(to folder: URL?, tidy: Bool, done: @escaping (Bool) -> Void) {
        run("That did not work. Nothing was switched.", done) { [sharing] in
            let place = sharing.place
            try sharing.moveFromCloud(to: folder, tidy: tidy)
            if folder == nil, let place { R2Keychain.delete(place) }
            return folder == nil ? "Done. The vault is on this Mac only." : "Done. The vault is shared through iCloud Drive again."
        }
    }

    func replaceKey(_ key: R2Key, done: @escaping (Bool) -> Void) {
        run("That did not work. The old key is still in use.", done) { [sharing] in
            guard let place = sharing.place else { throw StoreProblem.noKey }
            try sharing.useCloud(R2Store(place: place, key: key))
            try R2Keychain.save(key, for: place)
            return "The new key works."
        }
    }

    func setLeaveOut(_ ids: Set<String>) { run("That did not work.") { [sharing] in try sharing.setLeaveOut(ids); return "" } }
    var place: R2Place? { sharing.place }

    func allow(_ found: Sharing.Found) {
        busy = true; note = ""
        withApproval("share your passwords with \(found.mac.name). Both Macs should show \(found.number)", { [sharing] in try sharing.approve(found, context: $0) }) { [weak self] problem in
            self?.busy = false; self?.note = problem ?? ""; self?.refresh()
        }
    }

    private func run(_ failure: String, _ done: @escaping (Bool) -> Void = { _ in }, _ work: @escaping () throws -> String) {
        busy = true; note = ""
        queue.async { [weak self] in
            var text = failure, worked = false
            do { text = try work(); worked = true } catch let error as StoreProblem { text = failure + " " + error.localizedDescription } catch let error as PassRatError { text = failure + " " + error.localizedDescription } catch {}
            let host = self?.sharing.worker
            DispatchQueue.main.async { self?.busy = false; self?.note = text; self?.worker = host; self?.refresh(); done(worked) }
        }
    }

    // MARK: Links and devices

    func connectWorker(_ address: String) {
        run("PassRat can't use that address.") { [sharing] in
            guard let host = WorkerAddress.host(address) else { return "That isn't an address." }
            // Without a token, a PassRat Worker answers this with "cut_off".
            var request = URLRequest(url: URL(string: "https://\(host)/v1/files")!, timeoutInterval: 15), found: Data?
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let done = DispatchSemaphore(value: 0)
            URLSession(configuration: .ephemeral).dataTask(with: request) { data, _, _ in found = data; done.signal() }.resume()
            done.wait()
            guard let found, String(decoding: found.prefix(200), as: UTF8.self).contains("\"cut_off\"") else { return "There is no PassRat Worker at that address." }
            try sharing.setWorker(host)
            return ""
        }
    }

    func loadLinks() {
        guard worker != nil else { return }
        queue.async { [weak self, sharing] in
            guard let links = try? sharing.links() else { return }
            DispatchQueue.main.async { if self?.links != links { self?.links = links } }
        }
    }

    func cancel(_ link: SentLink) { run("The link could not be cancelled.") { [sharing] in try sharing.cancelLink(id: link.id); return "" }; loadLinks() }

    func makeLink(_ label: String, hours: Int, _ done: @escaping (String) -> Void, _ content: @escaping () throws -> LinkContent) {
        var made = ""
        run("The link could not be made.", { if $0 { done(made) } }) { [sharing] in made = try sharing.makeLink(try content(), label: label, lasts: TimeInterval(hours * 3600)); return "" }
        loadLinks()
    }

    /// For something from the vault, which needs Touch ID.
    func makeLink(_ label: String, hours: Int, approve reason: String, _ done: @escaping (String) -> Void, _ content: @escaping (LAContext) throws -> LinkContent) {
        var opened: LinkContent?
        busy = true; note = ""
        withApproval(reason, { opened = try content($0) }) { [weak self] problem in
            self?.busy = false; self?.note = problem ?? ""
            if let opened { self?.makeLink(label, hours: hours, done) { opened } }
        }
    }

    func makeSerial(_ name: String, _ shared: Set<String>, edits: Bool, done: @escaping (String) -> Void) {
        var made = ""
        run("The serial key could not be made.", { if $0 { done(made) } }) { [sharing] in made = try sharing.makeSerial(name: name, shared: shared, edits: edits); return "" }
    }

    func cancel(_ serial: SerialState) { run("The serial key could not be cancelled.") { [sharing] in try sharing.cancelSerial(id: serial.id); return "" } }
    func remove(_ person: Person) { run("What you shared is taken away, but the Worker couldn't be reached to cut the device off. Try again later.") { [sharing] in try sharing.remove(person: person.id); return "" } }

    func allow(_ serial: SerialState) {
        guard let number = serial.number else { return }
        approve("let \(serial.name) open what you share with it. Both should show \(number)") { [sharing] in try sharing.approve(serial: serial.id, number: number, context: $0) }
    }
    func edit(_ person: Person, name: String, shared: Set<String>, edits: Bool, done: @escaping (Bool) -> Void) {
        approve(edits && !person.mayEdit ? "let \(name) add, change and delete what you share with it" : "change what \(name) may open", done) { [sharing] in try sharing.edit(person: person.id, name: name, shared: shared, edits: edits, context: $0) }
    }
    private func approve(_ reason: String, _ done: @escaping (Bool) -> Void = { _ in }, _ work: @escaping (LAContext) throws -> Void) {
        busy = true; note = ""
        withApproval(reason, work) { [weak self] problem in self?.busy = false; self?.note = problem ?? ""; self?.refresh(); done(problem == nil) }
    }
}

/// The key for the bucket, in this Mac's login Keychain. Only PassRat can read it without macOS asking.
enum R2Keychain {
    /// Test copies use another name, so they never touch the real key.
    private static let service = (Bundle.main.bundleIdentifier ?? "PassRat") + ".r2"
    private static func query(_ place: R2Place) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "\(place.endpoint.host ?? "")/\(place.bucket)"]
    }
    static func save(_ key: R2Key, for place: R2Place) throws {
        let data = try JSONEncoder().encode(key)
        var status = SecItemUpdate(query(place) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(place).merging([kSecValueData: data, kSecAttrLabel: "PassRat R2 key"]) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StoreProblem.keychain }
    }
    static func load(_ place: R2Place) -> R2Key? {
        var found: CFTypeRef?
        guard SecItemCopyMatching(query(place).merging([kSecReturnData: true]) { $1 } as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return try? JSONDecoder().decode(R2Key.self, from: data)
    }
    static func delete(_ place: R2Place) { SecItemDelete(query(place) as CFDictionary) }
    static func open(_ place: R2Place) throws -> SyncStore {
        guard let key = load(place) else { throw StoreProblem.noKey }
        return R2Store(place: place, key: key)
    }
}

/// What is ready and what still needs a click.
struct SetupView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var setup: SetupModel
    let allowFilling: () -> Void
    let share: () -> Void
    @State private var canFill = AXIsProcessTrusted()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            row(canFill, "Page filling", canFill ? "On." : "Lets PassRat put a password in a login page. Turn on PassRat in the list that opens.",
                canFill ? nil : ("Allow…", allowFilling))
            row(setup.claude == true, "Claude", claudeText, nil)
            row(setup.chrome == true, "Chrome extension", chromeText, setup.chrome == true ? ("Show Folder", setup.showExtension) : nil)
            row(!model.state.sharedWith.isEmpty, "Shared with my other Mac", model.state.sharedWith.isEmpty ? "Use the same logins on your other Mac." : "On.",
                (model.state.isOn ? "Show…" : "Share", share))
            words("PassRat lives behind the key icon in the menu bar. It keeps running when you close this window.").foregroundStyle(.secondary)
        }
        .padding(20).frame(maxWidth: 560, alignment: .leading)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in canFill = AXIsProcessTrusted() }
    }

    private var claudeText: String {
        switch setup.claude {
        case true: return "Connected. New Claude Code sessions can use it. Choose its projects under Agents."
        case false: return "Claude Code was not found on this Mac. Install it, then open PassRat again."
        default: return "Connecting…"
        }
    }

    private var chromeText: String {
        switch setup.chrome {
        case true: return "To add it, open chrome://extensions in Chrome, turn on Developer mode and drag the folder onto that page. Already added? Click its reload arrow there."
        case false: return "PassRat couldn't write the extension folder."
        default: return "Preparing…"
        }
    }

    private func row(_ done: Bool, _ title: String, _ text: String, _ button: (String, () -> Void)?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle").foregroundStyle(done ? .green : .secondary).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if let button { Button(button.0, action: button.1) }
        }
    }
}

final class SetupModel: ObservableObject {
    @Published var chrome: Bool?
    @Published var claude: Bool?
    private let installer: Installer
    init(_ installer: Installer) { self.installer = installer }

    func run() {
        DispatchQueue.global().async { [self] in
            let chromeReady = (try? installer.connectChrome()) != nil
            DispatchQueue.main.async { self.chrome = chromeReady }
            let claudeReady = installer.connectClaude()
            DispatchQueue.main.async { self.claude = claudeReady }
        }
    }

    func showExtension() { NSWorkspace.shared.activateFileViewerSelecting([installer.extensionFolder]) }
}
