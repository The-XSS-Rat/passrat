import AppKit
import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRat
@testable import PassRatCore

struct SoftKey: VaultKey {
    let key = P256.KeyAgreement.PrivateKey()
    var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
    func open(encapsulatedKey: Data, ciphertext: Data, binding: Data, context: LAContext) throws -> Data {
        var r = try HPKE.Recipient(privateKey: key, ciphersuite: Scheme.suite, info: Scheme.info, encapsulatedKey: encapsulatedKey)
        return try r.open(ciphertext, authenticating: binding)
    }
}

/// A shared place in memory.
final class MemoryBucket: SyncStore {
    private let lock = NSLock()
    private var held: [String: Data] = [:]
    var files: [String: Data] { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
    /// Thrown by every call while it is set.
    var problem: Error?
    private func check() throws { if let problem { throw problem } }
    func names() throws -> [String] { try check(); return Array(files.keys) }
    func read(_ name: String) throws -> Data? { try check(); return files[name] }
    func write(_ name: String, _ data: Data) throws { try check(); files[name] = data }
    func delete(_ name: String) throws { try check(); files[name] = nil }
    func has(_ name: String) throws -> Bool { try check(); return files[name] != nil }
}

/// A made-up vault in a temporary folder, and a stand-in for everything PassRat uses of this Mac. No test that starts here can
/// ask for Touch ID, open a panel, change the clipboard or settings, or look at a real browser.
class AppCase: XCTestCase {
    var dir: URL!, vault: Vault!, service: Service!, model: AppModel!, bucket: MemoryBucket!, sharing: Sharing!, share: ShareModel!, project: Project!
    /// What the person was asked to approve, and what they say.
    var asked: [String] = [], approves = true
    /// What the person picks in the next panel, and whether they click the first button of an alert.
    var picks: [URL] = [], confirms = true, alerts: [String] = []
    var opened: [URL] = [], mayFill = false, browserPID: pid_t?

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Surroundings.approve = { [unowned self] _, reason, done in asked.append(reason); done(approves) }
        Surroundings.board = NSPasteboard.withUniqueName()
        Surroundings.pick = { [unowned self] _ in picks }
        Surroundings.confirm = { [unowned self] in alerts.append($0.messageText); return confirms }
        Surroundings.open = { [unowned self] in opened.append($0) }
        Surroundings.show = { [unowned self] in opened.append($0) }
        Surroundings.mayFill = { [unowned self] in mayFill }
        Surroundings.pid = { [unowned self] _ in browserPID }
        Surroundings.filler = { _ in Filler(shellOrigins: [], screen: .init(value: { _, _ in nil }, set: { _, _, _ in false }, pause: { _ in })) }
        Surroundings.wake = { _ in }
        Surroundings.settings = UserDefaults(suiteName: "PassRatTests.\(dir.lastPathComponent)")!

        vault = try Vault(directory: dir, key: SoftKey(), name: "Test Mac")
        service = Service(vault: vault, book: AgentBook(directory: dir), log: ActivityLog(directory: dir))
        project = try vault.addProject(name: "Backend")
        try vault.saveSecrets([.init(name: "API_KEY", value: "made-up-value"), .init(name: "DB_URL", value: "made-up-url")], project: project.id, environment: "dev")
        try vault.save([.init(site: "https://mail.example", username: "rat@example.com", password: "pw-1"), .init(site: "https://bank.example", username: "rat", password: "pw-2")])
        model = AppModel(service, github: GitHubModel(service, directory: dir, outside: .init(load: { nil }, save: { _ in }, delete: {}, send: { _ in throw GitHubProblem.noToken }, approve: { withApproval($0, $1, done: $2) })))
        bucket = MemoryBucket()
        sharing = Sharing(vault: vault, directory: dir, syncKey: P256.KeyAgreement.PrivateKey()) { [bucket] _ in bucket! }
        share = ShareModel(sharing)
    }
    override func tearDown() {
        Surroundings.settings.removePersistentDomain(forName: "PassRatTests.\(dir.lastPathComponent)")
        Surroundings.board.releaseGlobally()
        try? FileManager.default.removeItem(at: dir)
    }

    /// Puts sharing in the made-up bucket, with a Worker, so links and devices work.
    func moveToCloud() throws {
        _ = try sharing.moveToCloud(R2Place(endpoint: URL(string: "https://test.invalid")!, bucket: "made-up"), store: bucket, leaveOut: [], tidy: false)
        try sharing.setWorker("passrat.example.workers.dev")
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
