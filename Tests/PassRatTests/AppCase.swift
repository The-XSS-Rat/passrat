import AppKit
import AVFoundation
import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRat
@testable import PassRatCore

struct SoftKey: VaultKey {
    let key = P256.KeyAgreement.PrivateKey()
    var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
    /// How long the person takes to put a finger on Touch ID.
    static var pause: TimeInterval = 0
    func open(encapsulatedKey: Data, ciphertext: Data, binding: Data, context: LAContext) throws -> Data {
        if Self.pause > 0 { Thread.sleep(forTimeInterval: Self.pause) }
        // Like the chip: an approval that was taken back opens nothing.
        var problem: NSError?; if !context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem), problem?.code == LAError.invalidContext.rawValue { throw LAError(.invalidContext) }
        var r = try HPKE.Recipient(privateKey: key, ciphersuite: Scheme.suite, info: Scheme.info, encapsulatedKey: encapsulatedKey)
        return try r.open(ciphertext, authenticating: binding)
    }
}

/// A shared place in memory.
final class MemoryBucket: SyncStore {
    private let lock = NSLock()
    private var held: [String: Data] = [:]
    /// A change of one file holds the lock from start to end, so it never undoes one that another thread makes.
    var files: [String: Data] {
        get { lock.withLock { held } }
        _modify { lock.lock(); defer { lock.unlock() }; yield &held }
    }
    private var thrown: Error?
    /// Thrown by every call while it is set.
    var problem: Error? { get { lock.withLock { thrown } } set { lock.withLock { thrown = newValue } } }
    private func check() throws { if let problem { throw problem } }
    func names() throws -> [String] { try check(); return Array(files.keys) }
    func read(_ name: String) throws -> Data? { try check(); return files[name] }
    func write(_ name: String, _ data: Data) throws { try check(); files[name] = data }
    func delete(_ name: String) throws { try check(); files[name] = nil }
    func has(_ name: String) throws -> Bool { try check(); return files[name] != nil }
}

/// A Keychain in memory, for the calls PassRat makes.
final class MemoryKeychain {
    private var items: [String: Data] = [:]; private let lock = NSLock()
    private func name(_ query: CFDictionary) -> String { let query = query as NSDictionary; return "\(query[kSecAttrService] ?? "") \(query[kSecAttrAccount] ?? "")" }
    private func data(_ query: CFDictionary) -> Data? { (query as NSDictionary)[kSecValueData] as? Data }
    var keychain: Surroundings.Keychain {
        .init(update: { [self] query, new in lock.withLock { guard items[name(query)] != nil else { return errSecItemNotFound }; items[name(query)] = data(new); return errSecSuccess } },
              add: { [self] item, _ in lock.withLock { guard items[name(item)] == nil else { return errSecDuplicateItem }; items[name(item)] = data(item); return errSecSuccess } },
              find: { [self] query, found in lock.withLock { guard let item = items[name(query)] else { return errSecItemNotFound }; found?.pointee = item as CFData; return errSecSuccess } },
              delete: { [self] query in lock.withLock { items.removeValue(forKey: name(query)) == nil ? errSecItemNotFound : errSecSuccess } })
    }
}

/// Settings in memory, so no test leaves a file in the Preferences folder.
final class MemorySettings: UserDefaults {
    private var held: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { held[key] }
    override func string(forKey key: String) -> String? { held[key] as? String }
    override func bool(forKey key: String) -> Bool { held[key] as? Bool ?? false }
    override func set(_ value: Any?, forKey key: String) { held[key] = value }
    override func set(_ value: Bool, forKey key: String) { held[key] = value }
    override func removeObject(forKey key: String) { held[key] = nil }
}

/// A made-up vault in a temporary folder, and a stand-in for everything PassRat uses of this Mac. No test that starts here can
/// ask for Touch ID, open a panel, change the clipboard, the Keychain or settings, fill the Trash, or look at a real browser.
class AppCase: XCTestCase {
    var dir: URL!, vault: Vault!, service: Service!, model: AppModel!, bucket: MemoryBucket!, sharing: Sharing!, share: ShareModel!, project: Project!
    /// What the person was asked to approve, and what they say.
    var asked: [String] = [], approves = true
    /// What the person picks in the next panel, and whether they click the first button of an alert.
    var picks: [URL] = [], confirms = true, alerts: [String] = []
    /// Windows that came up. They are see-through and take no clicks.
    var windows: [NSWindow] = []
    /// What the app did to itself: "activate", "dock", "no dock", "hide", "quit", "exit 1", "ping" and "trash name".
    var did: [String] = [], copies: [Surroundings.Copy] = [], commands: [String] = [], statusItem: NSStatusItem!
    /// Where iCloud Drive is, for a test that has one. Never the real one: another PassRat would find made-up Macs there.
    var cloudDrive: URL?
    /// Whether requests over the socket count as Chrome's.
    var askedByChrome = false
    /// Whether the camera may be used. Nothing is no camera.
    var camera: Bool?
    /// What would show the camera.
    var films: [(session: AVCaptureSession, reader: AVCaptureMetadataOutputObjectsDelegate)] = []
    /// The box someone types in, when a test has one.
    var editor: NSTextView?
    /// What was asked of a server, and what it says.
    var requests: [URLRequest] = [], answer: Data?
    /// Every wait takes a moment, for what happens after minutes.
    func hurry() { Surroundings.pause = { [unowned self] in waited.append($0); return 0.05 } }
    /// How many seconds each wait would have taken.
    var waited: [TimeInterval] = []
    /// Where each copied text may go.
    var copied: [NSPasteboard.ContentsOptions] = []
    var opened: [URL] = [], mayFill = false, browserPID: pid_t?

    /// The real steps that only look at this Mac or do nothing to it, kept before the first test replaces them.
    static let real = (cloudDrive: Surroundings.cloudDrive, pid: Surroundings.pid, filler: Surroundings.filler, isChrome: Surroundings.isChrome, wake: Surroundings.wake, copies: Surroundings.copies,
                       trash: Surroundings.trash, appear: Surroundings.appear, float: Surroundings.float, mayFill: Surroundings.mayFill, camera: Surroundings.camera, mayUseCamera: Surroundings.mayUseCamera, editor: Surroundings.editor, bucket: Surroundings.bucket, ask: Surroundings.ask, line: Surroundings.line, pause: Surroundings.pause, prepare: Surroundings.prepare)
    override func setUpWithError() throws {
        _ = Self.real
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Surroundings.approve = { [unowned self] _, reason, done in asked.append(reason); done(approves) }
        Surroundings.board = NSPasteboard.withUniqueName()
        Surroundings.pick = { [unowned self] _ in picks }
        Surroundings.pickLater = { [unowned self] _, done in if !picks.isEmpty { done(picks) } }
        Surroundings.prepare = { [unowned self] board, options in copied.append(options); Self.real.prepare(board, options) }
        Surroundings.confirm = { [unowned self] in alerts.append($0.messageText); return confirms }
        Surroundings.cloudDrive = { [unowned self] in cloudDrive }
        Surroundings.camera = { nil }
        Surroundings.film = { [unowned self] in films.append(($0, $1)) }
        Surroundings.editor = { [unowned self] in editor }
        Surroundings.startApp = { [unowned self] in did.append("start") }
        Surroundings.mayUseCamera = { [unowned self] in camera }
        Surroundings.open = { [unowned self] in opened.append($0) }
        Surroundings.show = { [unowned self] in opened.append($0) }
        Surroundings.mayFill = { [unowned self] in mayFill }
        Surroundings.pid = { [unowned self] _ in browserPID }
        Surroundings.filler = { _ in Filler(shellOrigins: [], screen: .init(value: { _, _ in nil }, set: { _, _, _ in false }, pause: { _ in })) }
        Surroundings.wake = { _ in }
        Surroundings.keychain = MemoryKeychain().keychain; Update.trash = { [unowned self] in did.append("trash \($0.lastPathComponent)") }; Surroundings.pause = { $0 }
        // Nothing here may reach a real bucket or server.
        Surroundings.bucket = { [unowned self] _, _ in bucket }
        Surroundings.ask = { [unowned self] in requests.append($0); return answer }
        Surroundings.isChrome = { [unowned self] _ in askedByChrome }
        let appear: (NSWindow) -> Void = { [unowned self] in $0.alphaValue = 0; $0.ignoresMouseEvents = true; if !windows.contains($0) { windows.append($0) } }
        Surroundings.appear = { window, _ in appear(window) }
        Surroundings.float = { window in appear(window); window.orderFrontRegardless() }
        Surroundings.activate = { [unowned self] in did.append("activate") }
        Surroundings.showInDock = { [unowned self] in did.append($0 ? "dock" : "no dock") }
        Surroundings.hide = { [unowned self] in did.append("hide") }
        Surroundings.quit = { [unowned self] in did.append("quit") }
        Surroundings.exit = { [unowned self] in did.append("exit \($0)") }
        Surroundings.ping = { [unowned self] in did.append("ping") }
        Surroundings.trash = { [unowned self] in did.append("trash \($0.lastPathComponent)") }
        Surroundings.copies = { [unowned self] in copies }
        Surroundings.asAdministrator = { [unowned self] in commands.append($0) }
        Surroundings.askToFill = { [unowned self] in mayFill }
        // A real place in the menu bar, but nothing to see there.
        Surroundings.statusItem = { [unowned self] in statusItem = NSStatusBar.system.statusItem(withLength: 0); statusItem.isVisible = false; return statusItem }
        // Short, because the address of a socket can't be long.
        Socket.folder = URL(fileURLWithPath: "/tmp/passrat-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: Socket.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Surroundings.settings = MemorySettings()

        vault = try Vault(directory: dir, key: SoftKey(), name: "Test Mac")
        service = Service(vault: vault, book: AgentBook(directory: dir), log: ActivityLog(directory: dir), codeSites: CodeSites(directory: dir))
        project = try vault.addProject(name: "Backend")
        try vault.saveSecrets([.init(name: "API_KEY", value: "made-up-value"), .init(name: "DB_URL", value: "made-up-url")], project: project.id, environment: "dev")
        try vault.save([.init(site: "https://mail.example", username: "rat@example.com", password: "pw-1"), .init(site: "https://bank.example", username: "rat", password: "pw-2")])
        model = AppModel(service, github: GitHubModel(service, directory: dir, outside: .init(load: { nil }, save: { _ in }, delete: {}, send: { _ in throw GitHubProblem.noToken }, approve: { withApproval($0, $1, done: $2) })))
        bucket = MemoryBucket()
        sharing = Sharing(vault: vault, directory: dir, syncKey: P256.KeyAgreement.PrivateKey()) { [bucket] _ in bucket! }
        share = ShareModel(sharing)
        // Its key goes in the Keychain in memory.
        service.openMailbox(in: dir, share)
    }
    /// Everything in the vault, as if another device shared it with this one.
    func fromElsewhere() throws {
        try vault.change { next in
            next.received = Received(at: Date(), logins: next.logins, projects: next.projects, secrets: next.secrets, files: next.files)
            next.logins = []; next.projects = []; next.secrets = []; next.files = []
        }
        model.reload()
    }
    override func tearDown() {
        SoftKey.pause = 0
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        try? FileManager.default.removeItem(at: Socket.folder)
        Surroundings.board.releaseGlobally()
        try? FileManager.default.removeItem(at: dir)
    }

    /// Puts sharing in the made-up bucket, with a Worker, so links and devices work.
    func moveToCloud(worker: Bool = true) throws {
        _ = try sharing.moveToCloud(R2Place(endpoint: URL(string: "https://test.invalid")!, bucket: "made-up"), store: bucket, leaveOut: [], tidy: false)
        if worker { try sharing.setWorker("passrat.example.workers.dev") }
        share = ShareModel(sharing)
    }
    /// Lets the main thread work until something is true.
    @discardableResult
    func wait(_ seconds: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() { guard Date() < end else { XCTFail("it never happened", file: file, line: line); return false }; RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return true
    }
    /// Runs something that may not be on the main thread, such as a request from an agent.
    func away<T>(_ work: @escaping () -> T) -> T {
        var result: T?
        DispatchQueue.global().async { let made = work(); DispatchQueue.main.async { result = made } }
        wait { result != nil }
        return result!
    }
}
