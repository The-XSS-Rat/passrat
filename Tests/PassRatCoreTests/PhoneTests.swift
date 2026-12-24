import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// Plays the Mac for a test of the iPhone app in the simulator, with made-up logins and the stand-in for R2.
/// PASSRAT_PHONE_PORT=<port of stand-in.py> PASSRAT_PHONE_FOLDER=<empty folder> swift test --filter PhoneTests
final class PhoneTests: XCTestCase {
    func testPairWithPhone() throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["PASSRAT_PHONE_PORT"], let path = env["PASSRAT_PHONE_FOLDER"] else { throw XCTSkip("only by hand") }
        let folder = URL(fileURLWithPath: path), ok = LAContext()
        let vault = try Vault(directory: folder, key: SoftKey(), name: "Test Mac")
        try vault.save(site: "one.example", username: "rat", password: "made-up-1")
        try vault.save(site: "name:Home Wi-Fi", username: "cheese", password: "made-up-2")
        let project = try vault.addProject(name: "Test project")
        try vault.saveSecrets([.init(name: "API_KEY", value: "made-up-3")], project: project.id, environment: "dev")
        let sharing = Sharing(vault: vault, directory: folder, syncKey: P256.KeyAgreement.PrivateKey())
        let place = R2Place(endpoint: URL(string: "http://127.0.0.1:\(port)")!, bucket: "passrat")
        _ = try sharing.moveToCloud(place, store: R2Store(place: place, key: R2Key(id: "test-id", secret: "test-secret")), leaveOut: [], tidy: false)
        var before = "", log = ""
        // `swift test` holds back what a test prints until it ends.
        func say(_ line: String) { log += line + "\n"; try? Data(log.utf8).write(to: folder.appendingPathComponent("log.txt")) }
        // Ends when a file named "done" appears.
        while !FileManager.default.fileExists(atPath: folder.appendingPathComponent("done").path) {
            sharing.sync()
            for found in sharing.state.found { say("NUMBER \(found.number)"); try sharing.approve(found, context: ok) }
            let now = try vault.list().map { "\($0.title) \($0.username) \(try vault.openPassword(id: $0.id, context: ok).password)" }.joined(separator: "; ")
            let line = "MAC shared with \(sharing.state.sharedWith.map(\.name)); problem \(sharing.state.problem ?? "none"); \(now)"
            if line != before { say(line); before = line }
            Thread.sleep(forTimeInterval: 2)
        }
    }
}
