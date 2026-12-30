import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// Plays the Mac for a test of the iPhone app in the simulator, with made-up logins and the real Worker on this Mac, see Tests/phone/worker.mjs.
/// PASSRAT_PHONE_PORT=<its second value> PASSRAT_PHONE_FOLDER=<empty folder> swift test --filter PhoneTests
/// Put a file named allow, edit, less, remove, again or done in the folder to make the Mac do that.
final class PhoneTests: XCTestCase {
    func testShareWithPhone() throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["PASSRAT_PHONE_PORT"], let path = env["PASSRAT_PHONE_FOLDER"] else { throw XCTSkip("only by hand") }
        let folder = URL(fileURLWithPath: path), ok = LAContext()
        let vault = try Vault(directory: folder, key: SoftKey(), name: "Test Mac")
        try vault.save([.init(site: "one.example", username: "rat", password: "made-up-1"), .init(site: "never.example", username: "rat", password: "never-shared")])
        let project = try vault.addProject(name: "Test project")
        try vault.saveSecrets([.init(name: "API_KEY", value: "made-up-3")], project: project.id, environment: "dev")
        for (name, key) in [("Test shop", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"), ("Other shop", "GEZDGNBVGY3TQOJQ")] { _ = try vault.addCodes([try XCTUnwrap(CodeKey(name: name, typed: key))], context: ok) }
        let sharing = Sharing(vault: vault, directory: folder, syncKey: P256.KeyAgreement.PrivateKey())
        let place = R2Place(endpoint: URL(string: "http://127.0.0.1:\(port)")!, bucket: "passrat")
        _ = try sharing.moveToCloud(place, store: R2Store(place: place, key: R2Key(id: "test-id", secret: "test-secret")), leaveOut: [], tidy: false)
        try sharing.setWorker("worker.example")
        let login = "login/https://one.example/rat"
        var before = "", log = ""
        // `swift test` holds back what a test prints until it ends.
        func say(_ line: String) { log += line + "\n"; try? Data(log.utf8).write(to: folder.appendingPathComponent("log.txt")) }
        func asked(_ name: String) -> Bool {
            let url = folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            try? FileManager.default.removeItem(at: url)
            return true
        }
        func mint() throws { say("SERIAL \(try sharing.makeSerial(name: "My iPhone", shared: [login, project.id, Sharing.codes], edits: false))") }
        try mint()
        while !asked("done") {
            sharing.sync()
            for serial in sharing.state.serials { if let number = serial.number, asked("approve") { say("APPROVED \(number)"); try sharing.approve(serial: serial.id, number: number, context: ok) } }
            if asked("edit") { try vault.save(site: "one.example", username: "rat", password: "made-up-2"); say("EDITED") }
            if let phone = vault.people.first {
                if asked("less") { try sharing.edit(person: phone.id, name: phone.name, shared: [login], edits: phone.mayEdit, context: ok); say("LESS") }
                if asked("allow") { try sharing.edit(person: phone.id, name: phone.name, shared: phone.shared, edits: true, context: ok); say("ALLOWED") }
                if asked("remove") { try sharing.remove(person: phone.id); say("REMOVED") }
            }
            if asked("again") { try mint() }
            let line = "MAC numbers \(sharing.state.serials.map { $0.number ?? "-" }); people \(vault.people.map(\.name)); logins \(try vault.list().map { "\($0.title) \($0.username) \(try vault.openPassword(id: $0.id, context: ok).password)" }); secrets \(try vault.openSecrets(ids: vault.secrets(project: project.id).map(\.id), context: ok)); codes \(try vault.codes.map { "\($0.title) \(try vault.code(id: $0.id, context: ok).now)" }); problem \(sharing.state.problem ?? "none")"
            if line != before { say(line); before = line }
            Thread.sleep(forTimeInterval: 1)
        }
    }
}
