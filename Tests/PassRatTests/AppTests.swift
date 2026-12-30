import AppKit
import CryptoKit
import LocalAuthentication
import SwiftUI
import XCTest
@testable import PassRat
@testable import PassRatCore

private struct SoftKey: VaultKey {
    let key = P256.KeyAgreement.PrivateKey()
    var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
    func open(encapsulatedKey: Data, ciphertext: Data, binding: Data, context: LAContext) throws -> Data {
        var r = try HPKE.Recipient(privateKey: key, ciphersuite: Scheme.suite, info: Scheme.info, encapsulatedKey: encapsulatedKey)
        return try r.open(ciphertext, authenticating: binding)
    }
}

/// The app's parts with a made-up vault in a temporary folder. No window is ever put on screen.
final class AppTests: XCTestCase {
    var dir: URL!, service: Service!, project: Project!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        service = Service(vault: try Vault(directory: dir, key: SoftKey(), name: "Test Mac"), book: AgentBook(directory: dir), log: ActivityLog(directory: dir))
        project = try service.vault.addProject(name: "Backend")
        try service.vault.saveSecrets([.init(name: "API_KEY", value: "made-up-value"), .init(name: "DB_URL", value: "made-up-url")], project: project.id, environment: "dev")
        try service.vault.saveSecrets([.init(name: "API_KEY", value: "made-up-prod")], project: project.id, environment: "prod")
        try service.vault.save([.init(site: "https://mail.example", username: "rat@example.com", password: "pw-1"), .init(site: "https://bank.example", username: "rat", password: "pw-2")])
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func run(_ words: [String], _ names: [String] = ["API_KEY"], environment: String = "dev", token: String? = nil) -> Reply {
        service.handle(Request(action: "run", token: token, project: "backend", environment: environment, names: names, command: words, folder: dir.path, path: "/usr/bin:/bin"))
    }

    func testAgentOnlyGetsWhatIsAllowed() throws {
        var asked = 0, answer = RunAnswer.once
        service.askToRun = { ask in asked += 1; XCTAssertEqual(ask.names, ["API_KEY"]); return answer }
        // Nothing before access, and the same words for a project that doesn't exist.
        let refused = run(["echo", "x"])
        XCTAssertFalse(refused.ok); XCTAssertEqual(asked, 0)
        XCTAssertEqual(service.handle(Request(action: "secrets", project: "nope", environment: "dev")).message, service.handle(Request(action: "secrets", project: "Backend", environment: "dev")).message)
        XCTAssertFalse(service.handle(Request(action: "projects")).message.contains("Backend"))

        try service.book.setGrant(agent: Agent.claude, project: project.id, environments: ["dev"])
        XCTAssertEqual(service.handle(Request(action: "secrets", project: "Backend", environment: "dev")).message, "Backend, dev:\n- API_KEY\n- DB_URL")
        XCTAssertFalse(run(["echo"], environment: "prod").ok)
        let done = run(["sh", "-c", "echo got $API_KEY; test \"$API_KEY\" = made-up-value && echo right; echo db=$DB_URL"])
        XCTAssertEqual(done.message, "Exit code 0.\n\ngot [hidden]\nright\ndb=\n"); XCTAssertEqual(asked, 1)
        XCTAssertFalse(run(["echo"], []).ok); XCTAssertFalse(run(["echo"], ["NOPE"]).ok); XCTAssertEqual(asked, 1)
        answer = .deny
        XCTAssertFalse(run(["touch", "ran"]).ok); XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("ran").path))

        // One hour: the same command only, until something changes.
        answer = .hour; asked = 0
        _ = run(["true"]); _ = run(["true"]); XCTAssertEqual(asked, 1)
        _ = run(["true", "x"]); XCTAssertEqual(asked, 2)
        try service.vault.saveSecrets([.init(name: "API_KEY", value: "second-value")], project: project.id, environment: "dev")
        _ = run(["true"]); XCTAssertEqual(asked, 3)
        service.allowances.drop(); _ = run(["true"]); XCTAssertEqual(asked, 4)
        // Taking access away works right away, also through the window's model.
        let model = AppModel(service, github: madeUpGitHub().model)
        try service.book.setGrant(agent: Agent.claude, project: project.id, environments: [])
        XCTAssertFalse(run(["true"]).ok); XCTAssertTrue(service.allowances.all.isEmpty); _ = model
        // Taken away while the approval is open.
        try service.book.setGrant(agent: Agent.claude, project: project.id, environments: ["dev"])
        service.askToRun = { _ in try! self.service.book.setGrant(agent: Agent.claude, project: self.project.id, environments: []); return .once }
        XCTAssertFalse(run(["touch", "ran"]).ok); XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("ran").path))

        let log = String(decoding: try Data(contentsOf: dir.appendingPathComponent("activity.json")), as: UTF8.self)
        XCTAssertTrue(log.contains("API_KEY")); for value in ["made-up-value", "second-value"] { XCTAssertFalse(log.contains(value)) }
    }

    func testOtherAgentsAreSeparate() throws {
        let (agent, token) = try service.book.add(name: "Helper")
        XCTAssertFalse(service.handle(Request(action: "list", token: token)).ok)
        XCTAssertFalse(service.handle(Request(action: "list", token: "wrong")).ok)
        XCTAssertTrue(service.handle(Request(action: "list")).ok)
        try service.book.setLogins(agent: agent.id, true)
        XCTAssertEqual(service.handle(Request(action: "list", token: token)).logins?.count, 2)
        try service.book.setGrant(agent: agent.id, project: project.id, environments: ["prod"])
        XCTAssertTrue(service.handle(Request(action: "projects", token: token)).message.contains("Backend: prod"))
        XCTAssertFalse(service.handle(Request(action: "projects")).message.contains("Backend"))
        try service.book.remove(id: agent.id)
        XCTAssertFalse(service.handle(Request(action: "projects", token: token)).ok)
    }

    func testKeychain() throws {
        let place = R2Place(endpoint: URL(string: "https://test.invalid")!, bucket: "made-up-\(UUID().uuidString)")
        defer { R2Keychain.delete(place) }
        XCTAssertNil(R2Keychain.load(place))
        try R2Keychain.save(R2Key(id: "a", secret: "b"), for: place); try R2Keychain.save(R2Key(id: "a", secret: "c"), for: place)
        XCTAssertEqual(R2Keychain.load(place), R2Key(id: "a", secret: "c"))
        R2Keychain.delete(place); XCTAssertNil(R2Keychain.load(place))
    }

    func testNewPasswordIsTypedTwiceForClaude() {
        XCTAssertTrue(EntryView.ready("pw", again: "", fromClaude: false))
        XCTAssertFalse(EntryView.ready("", again: "", fromClaude: false))
        XCTAssertFalse(EntryView.ready("", again: "", fromClaude: true))
        XCTAssertFalse(EntryView.ready("pw", again: "", fromClaude: true))
        XCTAssertFalse(EntryView.ready("pw", again: "wp", fromClaude: true))
        XCTAssertTrue(EntryView.ready("pw", again: "pw", fromClaude: true))
    }

    /// GitHub with one repo and made-up names. Nothing leaves this Mac, and the Keychain isn't used.
    private final class Hub {
        var token: String?, names = ["API_KEY", "DB_URL", "MAIL_KEY", "STRIPE_KEY"], puts: [String] = [], approve = true, reasons: [String] = []
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        func send(_ request: URLRequest) throws -> (status: Int, headers: [String: String], data: Data) {
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer made_up_token_for_tests" else { return (401, [:], Data()) }
            let path = request.url!.path
            if request.httpMethod == "PUT" { puts.append(path); return (204, [:], Data()) }
            let secrets = "{\"secrets\":[" + names.map { "{\"name\":\"\($0)\",\"updated_at\":\"t\"}" }.joined(separator: ",") + "]}"
            let text = path == "/user/repos" ? "[{\"full_name\":\"rat/backend\",\"private\":true}]" : path.hasSuffix("/environments") ? "{\"environments\":[]}" : path.hasSuffix("public-key") ? "{\"key_id\":\"1\",\"key\":\"\(key)\"}" : secrets
            return (200, [:], Data(text.utf8))
        }
    }
    private func madeUpGitHub(_ token: String? = nil) -> (model: GitHubModel, hub: Hub) {
        let hub = Hub()
        hub.token = token
        let outside = GitHubModel.Outside(load: { hub.token }, save: { hub.token = $0 }, delete: { hub.token = nil }, send: hub.send) { reason, work, done in
            hub.reasons.append(reason)
            guard hub.approve else { done(PassRatError.notApproved.localizedDescription); return }
            do { try work(LAContext()); done(nil) } catch { done(error.localizedDescription) }
        }
        return (GitHubModel(service, directory: dir, outside: outside), hub)
    }
    private func wait(_ what: () -> Bool) { let end = Date().addingTimeInterval(10); while !what() && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }; XCTAssertTrue(what()) }

    func testGitHubBothWays() throws {
        let (model, hub) = madeUpGitHub()
        XCTAssertFalse(model.connected); model.connect("made_up_token_but_wrong") { _ in }; wait { !model.busy }; XCTAssertNil(hub.token); XCTAssertTrue(model.note.contains("doesn't accept"))
        model.lookIfDue(); XCTAssertFalse(model.busy)
        model.connect(" made_up_token_for_tests\n") { _ in }; wait { model.connected }; XCTAssertEqual(hub.token, "made_up_token_for_tests")
        // Names it already has are recognised, the rest is added without a value.
        model.check(); wait { model.look != nil }
        let find = try XCTUnwrap(model.look?.finds.first); XCTAssertEqual(model.targets[find.place], .init(project: project.id, name: "Backend", environment: "prod"))
        XCTAssertEqual(model.matches(find).map(\.state), [.filled, .elsewhere("Backend, dev"), .missing, .missing]); XCTAssertEqual(model.toAdd, 2)
        XCTAssertTrue(service.vault.wanted().isEmpty, "only after a click")
        model.addEmpty(); XCTAssertEqual(service.vault.wanted().map(\.name), ["MAIL_KEY", "STRIPE_KEY"]); XCTAssertEqual(model.toAdd, 0); XCTAssertTrue(hub.puts.isEmpty)
        // An agent sees that they are empty and can't use them.
        try service.book.setGrant(agent: Agent.claude, project: project.id, environments: ["prod"])
        XCTAssertTrue(service.handle(Request(action: "secrets", project: "Backend", environment: "prod")).message.contains("MAIL_KEY (no value yet"))
        XCTAssertFalse(service.handle(Request(action: "run", project: "Backend", environment: "prod", names: ["MAIL_KEY"], command: ["true"], folder: dir.path, path: "/usr/bin")).ok)
        // Once a day, and only told about what is new. No names, because an open message can also be read on the phone.
        model.lookIfDue(); XCTAssertFalse(model.busy)
        hub.names.append("LATER_KEY")
        var file = String(decoding: try Data(contentsOf: dir.appendingPathComponent("github.json")), as: UTF8.self)
        file = file.replacingOccurrences(of: "\"checked\":[0-9.]+", with: "\"checked\":1", options: .regularExpression); try Data(file.utf8).write(to: dir.appendingPathComponent("github.json"))
        let later = madeUpGitHub("made_up_token_for_tests"); later.hub.names = hub.names
        later.model.lookIfDue(); wait { !later.model.busy }
        XCTAssertEqual(service.questions.all.map(\.text), ["1 new secret name on GitHub isn't in PassRat yet. 2 entries are still empty. Open PassRat and choose GitHub to see which."])
        later.model.lookIfDue(); XCTAssertFalse(later.model.busy)

        let place = GitHubPlace(repo: "rat/backend"), secrets = service.vault.secrets(project: project.id, environment: "prod")
        var rows: [GitHubRow] = []; model.rows(for: project, "prod", in: place) { rows = $0 }; wait { !rows.isEmpty }
        XCTAssertEqual(rows.map(\.state), [.other]); XCTAssertEqual(rows.map(\.secret.name), ["API_KEY"], "empty ones are never offered")
        hub.approve = false; model.push(secrets, of: project, "prod", to: place) { _ in }; XCTAssertTrue(hub.puts.isEmpty); XCTAssertTrue(model.note.hasPrefix("Not approved"))
        hub.approve = true; model.push(secrets, of: project, "prod", to: place) { _ in }; XCTAssertEqual(hub.puts, ["/repos/rat/backend/actions/secrets/API_KEY"])
        XCTAssertEqual(hub.reasons.last, "send 1 secret from Backend, prod, to rat/backend on GitHub")
        XCTAssertTrue(service.log.all.last?.what.contains("API_KEY") == true); XCTAssertFalse(String(decoding: try Data(contentsOf: dir.appendingPathComponent("activity.json")), as: UTF8.self).contains("made-up-prod"))
        model.disconnect(); XCTAssertNil(hub.token); XCTAssertTrue(model.book.links.isEmpty)
    }

    func testAnUpdateWaitsOnlyWhileTheWindowIsUsed() throws {
        var use = LastUse(); XCTAssertFalse(use.isRecent(at: 1000))
        use.saw(key: false, at: 1000); XCTAssertTrue(use.isRecent(at: 1029)); XCTAssertFalse(use.isRecent(at: 1031))
        use.saw(key: true, at: 1000); XCTAssertTrue(use.isRecent(at: 1299)); XCTAssertFalse(use.isRecent(at: 1301))
        // While Touch ID is asked for, and the work after it, an update waits.
        let unlock = Unlock(), before = Unlock.working.value
        unlock.ask = { _, _ in XCTAssertEqual(Unlock.working.value, before + 1); return true }
        try unlock.with("test") { _ in XCTAssertEqual(Unlock.working.value, before + 1) }
        XCTAssertThrowsError(try unlock.with("test", fresh: true) { _ in throw PassRatError.notFound })
        XCTAssertEqual(Unlock.working.value, before)
    }

    /// Draws every page. With PASSRAT_PICTURES=folder the pictures are kept, to look at.
    func testPagesDraw() throws {
        _ = NSApplication.shared
        let model = AppModel(service, github: madeUpGitHub().model), share = ShareModel(Sharing(vault: service.vault, directory: dir, syncKey: P256.KeyAgreement.PrivateKey()))
        let join = JoinModel(Member(directory: dir, vault: service.vault, syncKey: P256.KeyAgreement.PrivateKey(), tokens: MemberKeychain(), files: true) { _ in fatalError("not joined") })
        let setup = SetupModel(Installer(app: dir.appendingPathComponent("PassRat.app"), home: dir))
        try service.book.setGrant(agent: Agent.claude, project: project.id, environments: ["dev"])
        _ = try service.book.add(name: "Deploy helper")
        service.log.add(Activity(agent: "Claude", what: "Ran with API_KEY: /usr/bin/curl https://api.example", project: "Backend", environment: "dev", ok: true))
        model.reload()
        try service.vault.addFile(Data(count: 40_000), name: "certificate.p12", project: project.id)
        for section in Section.allCases {
            if section == .agents { model.access = AccessAsk(agentID: Agent.claude, agent: "Claude", project: "Backend", environment: "prod", reason: "Check the live API") }
            if section == .agents { try service.book.link(ClaudeLink(id: "chan_other", name: "Shop", project: project.id), agent: Agent.claude, environments: ["dev"]); model.link = LinkAsk(agentID: Agent.claude, agent: "Claude", id: "chan_test", name: "My site", project: "backend"); model.reload() }
            model.section = section
            try draw(section.rawValue, MainView(model: model, share: share, join: join, setup: setup, allowFilling: {}), NSSize(width: 900, height: 600))
        }
        let command = try Command(["sh", "-c", "curl -H \"Authorization: Bearer $API_KEY\" https://api.example/v1/users"], folder: dir.path, path: "/bin")
        try draw("Run", RunView(ask: RunAsk(agent: "Claude", project: "Backend", environment: "dev", names: ["API_KEY"], command: command, seconds: 120)) { _ in })
        let questions = QuestionDesk(service.questions)
        _ = service.handle(Request(action: "ask", site: "https://claude.ai/code/session_1", name: "The old course links are ready to go live. When should I switch them on?", names: ["After the 17:30 posts (recommended)", "Now", "Not today"], reason: "Send old course links to the new pages"))
        _ = service.handle(Request(action: "ask", name: "Second?", names: ["Yes", "No"], reason: "Another thread"))
        questions.load()
        try draw("Question", QuestionView(desk: questions))
        questions.questions.forEach { _ = service.questions.withdraw($0.id) }
        _ = service.handle(Request(action: "notify", site: "https://claude.ai/code/session_1", name: "The release is ready. Please approve Touch ID on this Mac.", reason: "Release the new version"))
        questions.load(); try draw("Message", QuestionView(desk: questions))
        try draw("Secret", SecretView(vault: service.vault, agent: "Claude", close: {}, project: project.id, environment: "dev", name: "NEW_KEY"))
        let hub = madeUpGitHub("made_up_token_for_tests").model, hubApp = AppModel(service, github: hub)
        hub.check(); wait { hub.look != nil }
        try draw("GitHub found", GitHubView(model: hub, app: hubApp), NSSize(width: 700, height: 600))
        hub.addEmpty(); hubApp.reload(); hubApp.section = .github
        try draw("GitHub empty", MainView(model: hubApp, share: share, join: join, setup: setup, allowFilling: {}), NSSize(width: 900, height: 600))
        try draw("Project with empty ones", ProjectView(model: hubApp, project: service.vault.project(id: project.id)!, edit: {}, environment: "prod"), NSSize(width: 700, height: 400))
        let there = GitHubBook.rows(service.vault.secrets(project: project.id, environment: "dev"), on: [GitHubSecret(name: "DB_URL", updated: "t")], link: nil)
        try draw("Sync to GitHub", GitHubPushView(model: hub, project: project, environment: "dev", openGitHub: {}, close: {}, repo: "rat/backend", rows: there, picked: Set(there.map(\.id))))
        try draw("Entry", EntryView(vault: service.vault, fromClaude: true, close: {}, site: "https://mail.example", username: "rat"))
        try draw("EntryName", EntryView(vault: service.vault, fromClaude: false, close: {}, site: "", username: "", name: "Home Wi-Fi", noSite: true))
        try draw("EntryLine", EntryView(vault: service.vault, fromClaude: false, close: {}, site: "me@example.com github.com", username: ""))
        try draw("EntryShown", EntryView(vault: service.vault, fromClaude: false, close: {}, site: "https://new.example", username: "rat", password: "made-up-value", shown: true))
        try draw("EntryDiffers", EntryView(vault: service.vault, fromClaude: true, close: {}, site: "https://new.example", username: "rat", password: "made-up-value", again: "made-up-valeu"))
        var info = Registration(); info[.email] = "rat@example.com"; info[.givenName] = "Test"; info[.familyName] = "Rat"
        let asked: [Registration.Kind] = [.email, .givenName, .familyName, .phone]
        for (name, kind) in [("Assign", SignUpAsk.Kind.assign), ("Create", .create), ("Register locked", .register)] {
            try draw(name, SignUpView(service: service, ask: SignUpAsk(kind: kind, page: "https://mail.example", username: "rat@example.com", fields: asked, password: true), edit: {}) { _ in })
        }
        service.unlock.ask = { _, _ in true }; try service.vault.saveRegistration(info)
        try draw("Register", SignUpView(service: service, ask: SignUpAsk(kind: .register, page: "https://new.example", username: "rat@example.com", fields: asked, password: true), edit: {}, answer: { _ in }, info: info))
        try draw("RegistrationPage", RegistrationView(service: service, info: info), NSSize(width: 700, height: 600))
        // A key of 64 characters fits without making the window wider. Each of these windows can still be made wider.
        let key = String(repeating: "0123456789abcdef", count: 4)
        for (name, window) in [("Reveal", makeWindow(RevealView(title: "API_KEY from Backend, dev", value: key, close: {}))),
                               ("Entry", makeWindow(EntryView(vault: service.vault, fromClaude: false, close: {}, site: "https://new.example", username: "rat", password: key, shown: true)))] {
            window.isReleasedWhenClosed = false
            for _ in 0..<4 { window.layoutIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            XCTAssertEqual(window.contentLayoutRect.width, 720, accuracy: 1, name)
            window.setContentSize(NSSize(width: 1000, height: window.contentLayoutRect.height)); window.layoutIfNeeded()
            XCTAssertEqual(window.contentLayoutRect.width, 1000, accuracy: 1, "\(name) can't be made wider")
            window.close()
        }
        let main = makeWindow(MainView(model: model, share: share, join: join, setup: setup, allowFilling: {}), size: startSize(in: NSSize(width: 2000, height: 1200)))
        main.isReleasedWhenClosed = false
        for _ in 0..<4 { main.layoutIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(main.contentView?.frame.size, NSSize(width: 1100, height: 720)); main.close()
        XCTAssertEqual(startSize(in: NSSize(width: 1024, height: 640)), NSSize(width: 1024, height: 640))
        try draw("RevealLong", RevealView(title: "API_KEY from Backend, dev", value: key, close: {}))
        try draw("RevealLonger", RevealView(title: "API_KEY from Backend, dev", value: String(repeating: key, count: 5), close: {}))
        try draw("EntryLong", EntryView(vault: service.vault, fromClaude: false, close: {}, site: "https://new.example", username: "rat", password: key, shown: true))
        try draw("Reveal", RevealView(title: "API_KEY from Backend, dev", value: "made-up-value", close: {}))
        try draw("MoveToR2", MoveToCloudView(model: share, app: model, close: {}))
        try draw("MoveOut", MoveFromCloudView(model: share, people: true, close: {}))
        try draw("Files", ProjectView(model: model, project: project, edit: {}, showFiles: true), NSSize(width: 700, height: 400))
        let picks = Pick.names(Array(model.logins.prefix(1)), taken: [])
        try draw("Pick", PickView(model: model, project: project, environment: "dev", close: {}, picked: picks))
        let found = [("DISCORD_WEBHOOK", "~/notes/webhooks.md, DISCORD_WEBHOOK", "x" as String?), ("OPENPROJECT_KEY", "~/.config/openproject/config.json, apiKey", "y"), ("JENKINS_TOKEN", "~/.jenkins.xml, after “<token>”", nil)]
            .enumerated().map { ImportAsk.Item(id: $0.offset, name: $0.element.0, place: $0.element.1, value: $0.element.2) }
        try draw("ImportAsk", ImportAskView(ask: ImportAsk(agent: "Claude", project: project, environment: "dev", items: found), vault: service.vault, log: service.log, unlock: service.unlock, close: {}))
        try draw("SendOnce", SendOnceView(model: share, vault: service.vault, source: .typed, close: {}))
        try draw("NewSerial", NewSerialView(model: share, app: model, close: {}))
        let asks = PasskeyAsk(site: "github.example", challenge: "AAAA", account: "cmF0", username: "rat")
        _ = try service.vault.makePasskey(asks, page: "https://github.example"); _ = try service.vault.makePasskey(asks, page: "https://github.example")
        for (name, kind) in [("Passkey save", PasskeyQuestion.Kind.save), ("Passkey use", .use), ("Passkey already", .already)] {
            try draw(name, PasskeyView(question: PasskeyQuestion(kind: kind, page: "https://github.example", site: "github.example", username: "rat", choices: service.vault.passkeys)) { _ in })
        }
        model.reload(); model.section = .logins
        try draw("Logins with passkeys", MainView(model: model, share: share, join: join, setup: setup, allowFilling: {}), NSSize(width: 900, height: 600))
        let serial = "PR1-ABCDE-FGHJK-MNPQR-STVWX-YZ234-56789@passrat.example.workers.dev"
        try draw("NewSerial made", NewSerialView(model: share, app: model, close: {}, name: "my iPhone", made: serial))
        // What a camera reads is the key and nothing else.
        let code = try XCTUnwrap(qrCode(serial)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let large = CIImage(cgImage: code).samplingNearest().transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let read = CIDetector(ofType: CIDetectorTypeQRCode, context: nil)?.features(in: large.composited(over: CIImage.white.cropped(to: large.extent.insetBy(dx: -40, dy: -40)))) as? [CIQRCodeFeature]
        XCTAssertEqual(read?.map(\.messageString), [serial])
        // An export of two QR codes, made up, read from a picture.
        func export(_ part: UInt8) -> String {
            let account = Data([0x0A, 5]) + Data("rat-\(part)".utf8) + Data([0x12, 3]) + Data("rat".utf8) + Data([0x1A, 4]) + Data("Shop".utf8)
            return "otpauth-migration://offline?data=" + (Data([0x0A, UInt8(account.count)]) + account + Data([0x18, 2, 0x20, part, 0x28, 9])).base64EncodedString().addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        }
        let picture = try XCTUnwrap(qrCode(export(0))?.cgImage(forProposedRect: nil, context: nil, hints: nil)), big = CIImage(cgImage: picture).samplingNearest().transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        XCTAssertEqual(AddCodesView.read(big.composited(over: CIImage.white.cropped(to: big.extent.insetBy(dx: -40, dy: -40)))), [export(0)])
        var basket = CodeBasket()
        XCTAssertFalse(basket.take(serial)); XCTAssertFalse(basket.note.isEmpty)
        XCTAssertTrue(basket.take(export(0))); XCTAssertTrue(basket.take(export(0))); XCTAssertTrue(basket.isUnfinished); XCTAssertEqual(basket.missing, 1); XCTAssertEqual(basket.keys.count, 1); XCTAssertTrue(basket.note.isEmpty)
        try draw("Add codes", AddCodesView(vault: service.vault, unlock: service.unlock, close: {}))
        try draw("Add codes found", AddCodesView(vault: service.vault, unlock: service.unlock, close: {}, basket: basket))
        basket.take(export(1)); XCTAssertFalse(basket.isUnfinished); XCTAssertEqual(basket.keys.count, 2)
        _ = try service.vault.addCodes(basket.keys + [XCTUnwrap(CodeKey(name: "Bank", typed: "GEZDGNBV"))], context: LAContext())
        model.reload(); model.section = .codes; XCTAssertEqual(model.codes.count, 3)
        try draw("Codes filled", MainView(model: model, share: share, join: join, setup: setup, allowFilling: {}), NSSize(width: 900, height: 600))
        XCTAssertEqual(CodesView.words(("012345", 1, "678901")), "012345   for 1 more second\n678901   after that")
        try draw("Backup", BackupView(vault: service.vault, restoring: false, close: {}))
        // The same pages with everything set up.
        final class Bucket: SyncStore {
            var files: [String: Data] = [:]
            func names() -> [String] { Array(files.keys) }
            func read(_ name: String) -> Data? { files[name] }
            func write(_ name: String, _ data: Data) { files[name] = data }
            func delete(_ name: String) { files[name] = nil }
            func has(_ name: String) -> Bool { files[name] != nil }
        }
        let bucket = Bucket(), sharing = Sharing(vault: service.vault, directory: dir, syncKey: P256.KeyAgreement.PrivateKey()) { _ in bucket }
        _ = try sharing.moveToCloud(R2Place(endpoint: URL(string: "https://test.invalid")!, bucket: "made-up"), store: bucket, leaveOut: [], tidy: false)
        try sharing.setWorker("passrat.example.workers.dev")
        // The Worker is there, but no device yet.
        for (name, size) in [("Devices empty", NSSize(width: 900, height: 600)), ("Devices empty small", NSSize(width: 780, height: 480))] {
            model.section = .people
            try draw(name, MainView(model: model, share: ShareModel(sharing), join: join, setup: setup, allowFilling: {}), size)
        }
        _ = try sharing.makeSerial(name: "Sam", shared: [project.id], edits: false)
        try service.vault.setPerson(id: UUID().uuidString.lowercased(), name: "Alex", publicKey: P256.KeyAgreement.PrivateKey().publicKey.x963Representation,
                                    syncKey: P256.KeyAgreement.PrivateKey().publicKey.x963Representation, shared: [project.id, "login/https://bank.example/rat"], edits: true, context: LAContext())
        _ = try sharing.makeLink(.text("x"), label: "API_KEY from Backend, dev", lasts: 3600)
        let ready = ShareModel(sharing)
        ready.loadLinks(); model.reload()
        final class Line: PushLine { func send(_ request: URLRequest) -> Int? { 201 } }
        let phones = try Phones(directory: dir, line: Line()), phoneModel = PhoneModel(phones) { try sharing.placeForPhones() }
        ready.phones = phoneModel
        try draw("Add phone", AddPhoneView(model: phoneModel, close: {}))
        func settle(_ done: () -> Bool) { for _ in 0..<100 where !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) } }
        phoneModel.makeCode("My iPhone"); settle { phoneModel.code != nil }
        let invite = try XCTUnwrap(phones.waiting); XCTAssertEqual(phoneModel.code, invite.address)
        try draw("Add phone code", AddPhoneView(model: phoneModel, close: {}, name: "My iPhone"))
        let answer = ["endpoint": "https://web.push.apple.com/x", "publicKey": P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString(), "auth": Data(count: 16).base64EncodedString(), "key": Data(count: 32).base64EncodedString()]
        bucket.files["phone-\(invite.id).bin"] = try AES.GCM.seal(JSONEncoder().encode(answer), using: invite.derive("passrat-phone-pair-v1"), authenticating: Data("passrat-phone-v1 \(invite.id)".utf8)).combined!
        phoneModel.look(); settle { phoneModel.number != nil }
        try draw("Add phone number", AddPhoneView(model: phoneModel, close: {}, name: "My iPhone"))
        XCTAssertTrue(phones.all.isEmpty)
        // As if the person approved it, without a Touch ID question in a test.
        try phones.approve(number: XCTUnwrap(phoneModel.number), store: bucket)
        phoneModel.stop(); phoneModel.test(); settle { !phoneModel.note.isEmpty }
        XCTAssertEqual(phoneModel.all.map(\.name), ["My iPhone"]); XCTAssertNil(phoneModel.code); XCTAssertTrue(phoneModel.note.hasPrefix("Sent."))
        let editing = try XCTUnwrap(service.vault.people.first); XCTAssertTrue(editing.mayEdit)
        try draw("Edit device", EditPersonView(model: ready, app: model, person: editing, close: {}))
        try draw("DevicesPage", PeopleView(model: ready, join: join, app: model), NSSize(width: 720, height: 400))
        try draw("JoinBox", JoinBox(join: join), NSSize(width: 720, height: 120))
        try draw("StoragePage", StorageView(model: ready, app: model), NSSize(width: 720, height: 600))
        for section in [Section.links, .people] {
            model.section = section
            try draw("\(section.rawValue) ready", MainView(model: model, share: ready, join: join, setup: setup, allowFilling: {}), NSSize(width: 900, height: 600))
        }
    }

    private func draw<V: View>(_ name: String, _ view: V, _ size: NSSize? = nil) throws {
        let host = NSHostingController(rootView: view.background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .light)), window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(size ?? host.view.fittingSize)
        for _ in 0..<6 { window.layoutIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        let content = window.contentView!
        let picture = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: picture)
        XCTAssertGreaterThan(content.bounds.height, 80, name)
        // Long text wraps instead of making the window as wide as the text.
        if size == nil { XCTAssertLessThanOrEqual(content.bounds.width, 720, name) }
        // A page that is taller than its window moves out of view and looks empty.
        if let size { XCTAssertEqual(content.bounds.height, size.height, accuracy: 60, name) }
        func check(_ view: NSView) {
            guard !(view is NSScrollView) else { return }
            XCTAssertLessThanOrEqual(view.frame.height, content.bounds.height + 60, "\(name): \(type(of: view)) doesn't fit")
            view.subviews.forEach(check)
        }
        check(content)
        if let folder = ProcessInfo.processInfo.environment["PASSRAT_PICTURES"] {
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        }
        window.close()
    }

    func testPhoneRingsOnlyWhenNobodyIsAtTheMac() {
        var time = Date(), idle: TimeInterval = 0, rung: [PhoneAlert] = [], problem: String?, phones = true, waits = true
        let bell = PhoneBell(hasPhones: { phones }) { rung.append($0); return problem }
        bell.now = { time }; bell.idle = { idle }; bell.pause = { time += 1; idle += 1; if idle > 5000 { waits = false } }
        let start = time
        // Someone types the whole time, then walks away.
        bell.pause = { time += 1; idle = time.timeIntervalSince(start) < 100 ? 0 : idle + 1 }
        XCTAssertEqual(bell.wait(.question, atMost: 45) { true }, .later); XCTAssertEqual(rung, [])
        XCTAssertEqual(bell.wait(.question) { true }, .reached); XCTAssertEqual(rung, [.question])
        XCTAssertGreaterThanOrEqual(time.timeIntervalSince(start), 129)
        // Nobody is there already, but it still gives them half a minute.
        var before = time
        XCTAssertEqual(bell.wait(.access) { true }, .reached); XCTAssertEqual(time.timeIntervalSince(before), 30)
        // The same kind not more than once a minute.
        before = time
        XCTAssertEqual(bell.wait(.access) { true }, .reached); XCTAssertEqual(time.timeIntervalSince(before), 60)
        // Answered in time.
        before = time
        XCTAssertEqual(bell.wait(.device) { time.timeIntervalSince(before) < 20 }, .seen); XCTAssertEqual(rung.count, 3)
        problem = "No connection."; XCTAssertEqual(bell.wait(.device) { waits }, .failed("No connection."))
        phones = false; XCTAssertEqual(bell.wait(.device) { true }, .off)
    }

    func testPhonesShowTheOpenQuestions() throws {
        final class Bucket: SyncStore {
            var files: [String: Data] = [:], writes = 0, online = true
            func check() throws { if !online { throw PhoneProblem.unreachable } }
            func names() throws -> [String] { try check(); return Array(files.keys) }
            func read(_ name: String) throws -> Data? { try check(); return files[name] }
            func write(_ name: String, _ data: Data) throws { try check(); files[name] = data; writes += 1 }
            func delete(_ name: String) throws { try check(); files[name] = nil }
            func has(_ name: String) throws -> Bool { try check(); return files[name] != nil }
        }
        final class Line: PushLine { func send(_ request: URLRequest) -> Int? { 201 } }
        let bucket = Bucket(), phones = try Phones(directory: dir, line: Line()), shown = PhoneQuestions(phones, service.questions, service.log) { bucket }
        _ = service.handle(Request(action: "ask", name: "Which?", names: ["a", "b"], reason: "t"))
        XCTAssertFalse(shown.look()); XCTAssertEqual(bucket.writes, 0, "nothing leaves the Mac without a phone")

        let invite = try phones.invite(name: "My iPhone", host: "a.workers.dev", store: bucket)
        let answer = ["endpoint": "https://web.push.apple.com/x", "publicKey": P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString(), "auth": Data(count: 16).base64EncodedString(), "key": Data(count: 32).base64EncodedString()]
        bucket.files["phone-\(invite.id).bin"] = try AES.GCM.seal(JSONEncoder().encode(answer), using: invite.derive("passrat-phone-pair-v1"), authenticating: Data("passrat-phone-v1 \(invite.id)".utf8)).combined!
        try phones.approve(number: XCTUnwrap(phones.look(store: bucket)).number, store: bucket)
        bucket.writes = 0
        XCTAssertTrue(shown.look()); XCTAssertTrue(shown.look()); XCTAssertEqual(bucket.writes, 1, "only after a change")
        // An answer nobody signed changes nothing.
        let name = try XCTUnwrap(bucket.files.keys.first { $0.hasPrefix("ask-") }), id = try XCTUnwrap(service.questions.all.first).id, reply = name.replacingOccurrences(of: "ask-", with: "reply-").replacingOccurrences(of: ".bin", with: "-\(id).bin")
        bucket.files[reply] = Data(count: 300); XCTAssertTrue(shown.look()); XCTAssertNil(bucket.files[reply]); XCTAssertTrue(service.questions.isOpen(id))
        // Closed on the Mac while there was no connection: it keeps trying.
        service.questions.answer(id, "a"); bucket.online = false; XCTAssertTrue(shown.look())
        bucket.online = true; XCTAssertFalse(shown.look()); XCTAssertNil(bucket.files[name]); XCTAssertEqual(bucket.writes, 1)
    }

    func testTellsThePersonAndSaysIfThePhoneWasReached() throws {
        func tell(_ text: String = "Please approve the release.") -> Reply { service.handle(Request(action: "notify", name: text, names: ["a", "b"], reason: "Release")) }
        XCTAssertTrue(tell().message.contains("No phone gets alerts")); XCTAssertFalse(tell("").ok)
        let note = try XCTUnwrap(service.questions.all.first); XCTAssertTrue(note.isNote); XCTAssertTrue(note.isShowable); XCTAssertEqual(service.questions.all.count, 1)
        // A question still needs options.
        XCTAssertFalse(service.handle(Request(action: "ask", name: "What?", names: [], reason: "t")).ok)

        var problem: String?, rung = 0, time = Date()
        let bell = PhoneBell(hasPhones: { true }) { XCTAssertEqual($0, .attention); rung += 1; return problem }
        bell.now = { time }; bell.idle = { 500 }; bell.pause = { time += 1 }; service.bell = bell
        let reached = tell(); XCTAssertTrue(reached.ok); XCTAssertTrue(reached.message.contains("phone got an alert")); XCTAssertTrue(reached.message.contains(note.id)); XCTAssertEqual(rung, 1)
        time += 60; problem = "The phone is gone."; XCTAssertTrue(tell().message.contains("NOT reached: The phone is gone.")); XCTAssertEqual(rung, 2)
        time += 60; bell.pause = { time += 1; self.service.questions.answer(note.id, "OK, I read it.") }
        XCTAssertEqual(tell().message, "The person answered in PassRat: OK, I read it."); XCTAssertEqual(rung, 2)
        XCTAssertTrue(service.handle(Request(action: "ask", name: "Which?", names: ["a", "b"], reason: "t")).message.contains("their phone gets an alert"))
    }

    func testSignUpOnlyForChromeAndOnlyWhatWasChosen() throws {
        var shown: [SignUpAsk] = [], choice: SignUpChoice? = SignUpChoice(details: ["email": "rat@example.com", "phone": "not asked"])
        service.askSignUp = { shown.append($0); return choice }
        let ask = Request(action: "register", site: "https://new.example", username: "x\u{202E}y", from: "Chrome", fields: ["email", "city", "nonsense"])
        // Claude, another agent, or something that only says it is Chrome gets nothing, and nobody is asked.
        for action in ["register", "assign", "create"] { var r = ask; r.action = action; r.mark = "passrat-" + String(repeating: "a", count: 32); XCTAssertEqual(service.handle(r).code, "none") }
        XCTAssertTrue(shown.isEmpty)
        let reply = service.handle(ask, fromChrome: true)
        XCTAssertTrue(reply.ok); XCTAssertEqual(reply.details, ["email": "rat@example.com"], "only what the form asked for")
        XCTAssertEqual(shown.first?.fields, [.email, .city]); XCTAssertEqual(shown.first?.username, "xy"); XCTAssertEqual(shown.first?.password, false)
        XCTAssertFalse(String(decoding: try Data(contentsOf: dir.appendingPathComponent("activity.json")), as: UTF8.self).contains("rat@example.com"))
        choice = nil; XCTAssertEqual(service.handle(ask, fromChrome: true).code, "cancelled")
        // A new password needs a marked box, and an address that a browser can really be on.
        let count = shown.count
        for (site, mark) in [("https://new.example", nil), ("https://new.example", "evil"), ("http://new.example", "passrat-" + String(repeating: "a", count: 32))] {
            XCTAssertFalse(service.handle(Request(action: "create", site: site, from: "Chrome", mark: mark), fromChrome: true).ok)
        }
        XCTAssertEqual(shown.count, count); XCTAssertEqual(service.vault.list().count, 2)
    }

    func testRegistrationIsLockedByDefault() throws {
        var asked = 0, yes = true, time: UInt64 = 1
        service.unlock.now = { time }; service.unlock.ask = { _, _ in asked += 1; return yes }
        var info = Registration(); info[.city] = "Testville"; try service.vault.saveRegistration(info)
        // Something else was approved today. That doesn't open it.
        _ = try service.unlock.with("a") { _ in 1 }; XCTAssertFalse(service.registration.isOpen)
        yes = false; XCTAssertThrowsError(try service.registration.open()); XCTAssertFalse(service.registration.isOpen); XCTAssertEqual(asked, 2)
        yes = true; XCTAssertEqual(try service.registration.open(), info); XCTAssertEqual(asked, 3)
        _ = try service.registration.open(); XCTAssertEqual(asked, 3); XCTAssertTrue(service.registration.isOpen)
        time += 3_600_000_000_000; XCTAssertFalse(service.registration.isOpen); _ = try service.registration.open(); XCTAssertEqual(asked, 4)
        service.registration.close(); XCTAssertFalse(service.registration.isOpen); _ = try service.registration.open(); XCTAssertEqual(asked, 5)
    }

    func testGeneratedPasswords() {
        for length in [12, 24] { let made = GenerateButton.make(length); XCTAssertEqual(made.count, length); XCTAssertTrue(made.contains(where: \.isNumber)) }
    }

    func testOneTouchLastsADay() throws {
        let unlock = Unlock()
        var asked = 0, yes = true, time: UInt64 = 1
        unlock.now = { time }; unlock.ask = { _, _ in asked += 1; return yes }
        for _ in 0..<3 { _ = try unlock.with("a") { _ in 1 } }
        XCTAssertEqual(asked, 1); XCTAssertTrue(unlock.isOpen)
        // Something that needs the person right now always asks.
        _ = try unlock.with("a", fresh: true) { _ in 1 }; XCTAssertEqual(asked, 2)
        time += 24 * 3_600_000_000_000 - 1; _ = try unlock.with("a") { _ in 1 }; XCTAssertEqual(asked, 2)
        time += 1; XCTAssertFalse(unlock.isOpen); _ = try unlock.with("a") { _ in 1 }; XCTAssertEqual(asked, 3)
        unlock.close(); yes = false
        XCTAssertThrowsError(try unlock.with("a") { _ in XCTFail("not approved") }); XCTAssertFalse(unlock.isOpen); XCTAssertEqual(asked, 4)
        // When macOS ends the approval earlier, it asks again once.
        yes = true; _ = try unlock.with("a") { _ in 1 }
        var first = true
        XCTAssertEqual(try unlock.with("a") { _ -> Int in if first { first = false; throw CocoaError(.featureUnsupported) }; return 7 }, 7); XCTAssertEqual(asked, 6)
        // A login that is gone is no reason to ask again.
        XCTAssertThrowsError(try unlock.with("a") { _ in throw PassRatError.notFound }); XCTAssertEqual(asked, 6)
    }

    func testAddingAsksOnceADay() throws {
        let unlock = Unlock(), project = try service.vault.addProject(name: "adding")
        var asked = 0, yes = true
        unlock.ask = { _, _ in asked += 1; return yes }
        func add(_ name: String) -> String? {
            let done = expectation(description: name)
            var problem: String?
            unlock.approve("import \(name)", { [vault = service.vault] _ in try vault.saveSecrets([.init(name: name, value: "made-up")], project: project.id, environment: "dev") }) {
                XCTAssertTrue(Thread.isMainThread); problem = $0; done.fulfill()
            }
            wait(for: [done], timeout: 10)
            return problem
        }
        XCTAssertNil(add("ONE")); XCTAssertNil(add("TWO")); XCTAssertEqual(asked, 1)
        XCTAssertEqual(service.vault.secrets(project: project.id).map(\.name).sorted(), ["ONE", "TWO"])
        unlock.close(); yes = false
        XCTAssertEqual(add("THREE"), PassRatError.notApproved.localizedDescription); XCTAssertEqual(asked, 2)
        XCTAssertEqual(service.vault.secrets(project: project.id).count, 2)
    }

    func testPasskeysOnlyForChrome() throws {
        var asked = 0, touched = 0, seen: [PasskeyQuestion] = [], answer = PasskeyChoice.yes(nil)
        service.unlock.ask = { _, _ in touched += 1; return true }
        service.askPasskey = { asked += 1; seen.append($0); return answer }
        let make = Request(action: "passkeyCreate", site: "https://login.example.com", from: "Chrome", passkey: PasskeyAsk(site: "example.com", challenge: "AAAA", account: "cmF0", username: "rat"))
        // Anything can say it is Chrome.
        XCTAssertEqual(service.handle(make).code, "none"); XCTAssertEqual(asked, 0); XCTAssertEqual(service.vault.passkeys, [])
        let made = try XCTUnwrap(service.handle(make, fromChrome: true).passkey); XCTAssertEqual(touched, 1); XCTAssertEqual(service.vault.passkeys.map(\.username), ["rat"])
        var sign = Request(action: "passkeyGet", site: "https://login.example.com", from: "Chrome", passkey: PasskeyAsk(site: "example.com", challenge: "AAAA"))
        answer = .yes(service.vault.passkeys[0].id)
        XCTAssertEqual(service.handle(sign, fromChrome: true).passkey?.credential, made.credential)
        // Also when everything else is open for the day.
        XCTAssertEqual(touched, 2); XCTAssertTrue(service.unlock.isOpen)
        answer = .another; XCTAssertEqual(service.handle(sign, fromChrome: true).code, "another"); answer = .cancel; XCTAssertEqual(service.handle(sign, fromChrome: true).code, "cancelled"); XCTAssertEqual(touched, 2)
        // Picked in the page's login box already.
        asked = 0; sign.id = service.vault.passkeys[0].id; XCTAssertTrue(service.handle(sign, fromChrome: true).ok); XCTAssertEqual(asked, 0); XCTAssertEqual(touched, 3)
        // Another site, or another account's key: Chrome goes on by itself.
        sign.site = "https://example.com.evil.test"; XCTAssertEqual(service.handle(sign, fromChrome: true).code, "none")
        // The site says the account has this one.
        var again = make; again.passkey?.credentials = [made.credential]; answer = .yes(nil)
        XCTAssertEqual(service.handle(again, fromChrome: true).code, "exists"); XCTAssertEqual(seen.last?.kind, .already); XCTAssertEqual(service.vault.passkeys.count, 1)
        let log = String(decoding: try Data(contentsOf: dir.appendingPathComponent("activity.json")), as: UTF8.self); XCTAssertTrue(log.contains("Signed in with a passkey"))
    }

    func testLoginsWithoutAWebsiteAreNeverFilled() throws {
        var asked: [String] = []
        service.showEntryBox = { site, _ in asked.append(site); return true }
        let answers = [Request(action: "add", name: "Home Wi-Fi"), Request(action: "add", site: "mail.example")].map { ask -> Reply in
            var reply: Reply?
            let done = expectation(description: "answered")
            DispatchQueue.global().async { [service] in reply = service!.handle(ask); done.fulfill() }
            wait(for: [done], timeout: 5)
            return reply!
        }
        XCTAssertTrue(answers.allSatisfy(\.ok)); XCTAssertEqual(asked, ["name:Home Wi-Fi", "https://mail.example"])
        XCTAssertFalse(service.handle(Request(action: "add", name: " ")).ok); XCTAssertFalse(service.handle(Request(action: "add")).ok)
        let wifi = try service.vault.save(site: "name:Home Wi-Fi", username: "", password: "made-up")
        let reply = service.handle(Request(action: "fill", id: wifi.id))
        XCTAssertFalse(reply.ok); XCTAssertTrue(reply.message.contains("no website")); XCTAssertFalse(reply.message.contains("made-up"))
        XCTAssertFalse(service.handle(Request(action: "match", site: "name:Home Wi-Fi")).ok)
    }

    func testOnlyThePersonAnswersAQuestion() throws {
        let book = service.questions
        var time = Date()
        book.now = { time }
        func ask(_ text: String = "Which colour?", _ options: [String] = ["Red", "Blue"], topic: String = "Paint the shed", token: String? = nil) -> Reply {
            service.handle(Request(action: "ask", token: token, name: text, names: options, reason: topic))
        }
        func state(_ id: String) -> String? { service.handle(Request(action: "answer", id: id)).code }
        for bad in [ask(""), ask(String(repeating: "x", count: 501)), ask("a", ["One"]), ask("a", ["Same", "Same"]), ask("a", ["", "b"]), ask("a", (1...6).map(String.init)), ask(topic: " "), ask(token: "wrong")] { XCTAssertFalse(bad.ok) }
        XCTAssertEqual(book.all, [])

        XCTAssertTrue(ask("Which\ncolour?\u{202E}").ok)
        let first = try XCTUnwrap(book.all.first)
        XCTAssertEqual(first.text, "Which colour?"); XCTAssertEqual(first.agent, "Claude"); XCTAssertEqual(state(first.id), "waiting")
        // Asking again doesn't make a second one, and no request can answer.
        XCTAssertTrue(ask().message.contains(first.id)); XCTAssertEqual(book.all.count, 1)
        for action in ["answered", "dismiss", "reply"] { XCTAssertFalse(service.handle(Request(action: action, id: first.id, name: "Red")).ok) }
        _ = service.handle(Request(action: "answer", id: first.id, name: "Red", names: ["Red"])); XCTAssertEqual(state(first.id), "waiting")

        let desk = QuestionDesk(book)
        desk.input.now = { time }
        // A program's click, a click through Accessibility, and one that came too soon.
        desk.input.shown(); time += 1
        desk.input.pressed(byProcess: 123); desk.answer(first, "Red"); XCTAssertEqual(state(first.id), "waiting"); XCTAssertFalse(desk.problem.isEmpty)
        desk.input.pressed(byProcess: nil); desk.answer(first, "Red"); XCTAssertEqual(state(first.id), "waiting")
        desk.input.shown(); desk.input.pressed(byProcess: 0); desk.answer(first, "Red"); XCTAssertEqual(state(first.id), "waiting")
        time += 1
        // A real click somewhere else in the panel doesn't open the door for a program.
        desk.input.pressed(byProcess: 0); desk.input.released(); time += 0.4; desk.answer(first, "Red"); XCTAssertEqual(state(first.id), "waiting")
        desk.input.pressed(byProcess: 0); desk.input.cancel(); desk.answer(first, "Red"); XCTAssertEqual(state(first.id), "waiting")
        desk.input.pressed(byProcess: 0); desk.input.released(); time += 0.1; desk.answer(first, "Blue")
        XCTAssertEqual(service.handle(Request(action: "answer", id: first.id)).message, "The person answered in PassRat: Blue")
        XCTAssertFalse(desk.input.use()); XCTAssertFalse(book.answer(first.id, "Red"))

        _ = ask("Second?"); let second = book.all[0].id; book.answer(second, nil); XCTAssertEqual(state(second), "dismissed")
        _ = ask("Third?"); let third = book.all[0].id; XCTAssertTrue(service.handle(Request(action: "withdraw", id: third)).ok); XCTAssertEqual(state(third), "gone")
        for bad in ["https://claude.ai.evil.test/x", "https://evil.test/claude.ai", "http://claude.ai/x", "file:///Applications", "claude://evil/x", "https://a@claude.ai/", "https://claude.ai:8443/", "https://claude.ai/ x", "https://claude.ai/settings", "https://claude.ai/oauth/authorize?x=1",
                    "https://claude.ai/code/artifact/1", "claude://claude.ai/new?q=hi", "https://claude.ai/code/project/chan_1/../../settings", "https://claude.ai/chat/%2e%2e", "https://claude.ai/chat/1?q=hi", "https://claude.ai/chat/1#x",
                    "https://claude.ai/code/project/chan_1?thread=cmsg_1&q=hi", "https://claude.ai/chat/1\n", "https://claude.ai/code/project/chan_1?q=cmsg_1", " https://claude.ai/chat/1"] {
            XCTAssertFalse(service.handle(Request(action: "ask", site: bad, name: "Bad link?", names: ["a", "b"], reason: "t")).ok, bad)
        }
        XCTAssertEqual(book.all, [])
        for good in ["https://claude.ai/chat/1a-2b", "https://claude.ai/code/session_1a", "https://claude.ai/code/project/chan_1", "https://claude.ai/code/project/chan_1?thread=cmsg_1"] { XCTAssertEqual(Question.link(good)?.absoluteString, good) }
        let address = "claude://claude.ai/epitaxy/local_1a-2b"
        XCTAssertTrue(service.handle(Request(action: "ask", site: address, name: "Good link?", names: ["a", "b"], reason: "t")).ok)
        XCTAssertEqual(book.all[0].link?.absoluteString, address); XCTAssertTrue(book.all[0].isShowable); _ = book.withdraw(book.all[0].id)
        for number in 1...10 { XCTAssertTrue(ask("Number \(number)?").ok) }
        XCTAssertFalse(ask("One more?").ok)
        time += QuestionBook.lasts + 1; XCTAssertEqual(book.all, []); XCTAssertEqual(state(first.id), "gone")
    }

    func testTheMenuBringsThePanelToTheMiddleOfTheScreen() {
        // A second display to the right, as macOS counts it.
        let screen = NSRect(x: 2560, y: 198, width: 1920, height: 1050), size = NSSize(width: 380, height: 240)
        XCTAssertEqual(QuestionDesk.corner(of: size, in: screen, centered: true), NSPoint(x: 3330, y: 843))
        XCTAssertEqual(QuestionDesk.corner(of: size, in: screen, centered: false), NSPoint(x: 4084, y: 1232))
        func item(_ options: [String]) -> Question { Question(id: "x", agent: "Claude", topic: "t", text: "Hi", options: options, at: Date()) }
        XCTAssertEqual(QuestionDesk.menuTitle([item([])]), "Show Message"); XCTAssertEqual(QuestionDesk.menuTitle([item([]), item([])]), "Show 2 Messages")
        XCTAssertEqual(QuestionDesk.menuTitle([item(["a", "b"])]), "Show Question"); XCTAssertEqual(QuestionDesk.menuTitle([item([]), item(["a", "b"])]), "Show 2 Questions")
    }

    func testOpenQuestionsSurviveAnUpdateButAnswersAreNotSaved() throws {
        var time = Date()
        let book = QuestionBook(directory: dir)
        book.now = { time }
        let ids = try ["One?", "Two?"].map { try XCTUnwrap(book.add(agent: "Claude", topic: "t", text: $0, options: ["a", "b"])).id }
        book.answer(ids[0], "made-up-answer")
        let file = try Data(contentsOf: dir.appendingPathComponent("questions.json"))
        XCTAssertFalse(String(decoding: file, as: UTF8.self).contains("made-up-answer"))
        let after = QuestionBook(directory: dir)
        XCTAssertEqual(after.all.map(\.id), [ids[1]]); XCTAssertEqual(after.state(ids[1]), .open); XCTAssertEqual(after.state(ids[0]), .gone)
        // What another program put in the file: too long, or from the future so that it never ends.
        func put(_ text: String, _ at: Date) throws {
            try JSONEncoder().encode([Question(id: "x", agent: "Claude", topic: "t", text: text, options: ["a", "b"], at: at)]).write(to: dir.appendingPathComponent("questions.json"))
        }
        try put("Fine?", Date()); XCTAssertEqual(QuestionBook(directory: dir).all.count, 1)
        try put(String(repeating: "x", count: 501), Date()); XCTAssertEqual(QuestionBook(directory: dir).all, [])
        try put("Fine?", Date().addingTimeInterval(60)); XCTAssertEqual(QuestionBook(directory: dir).all, [])
        // Gone an hour after it was first read.
        time += 7200; XCTAssertEqual(book.state(ids[0]), .answered("made-up-answer"))
        time += 3599; XCTAssertEqual(book.state(ids[0]), .answered("made-up-answer"))
        time += 2; XCTAssertEqual(book.state(ids[0]), .gone)
    }

    func testWaiterEndsWithTheAnswer() {
        var replies: [Reply?] = [nil, Reply(ok: true, message: "", code: "waiting"), nil, Reply(ok: false, message: "PassRat closed before answering."), Reply(ok: true, message: "yes", code: "answered")]
        let done = Waiter.run(id: "x", every: 1, patience: 3) { _ in replies.removeFirst() }
        XCTAssertEqual(done.text, "yes"); XCTAssertTrue(done.ok); XCTAssertTrue(replies.isEmpty)
        XCTAssertFalse(Waiter.run(id: "x", every: 1, patience: 3) { _ in nil }.ok)
        XCTAssertFalse(Waiter.run(id: "x", every: 1) { _ in Reply(ok: false, message: "", code: "gone") }.ok)
    }

    func testLinkedClaudeProject() throws {
        let shop = try service.vault.addProject(name: "Shop")
        func list(_ id: String?) -> String { service.handle(Request(action: "projects", claude: id)).message }
        var asked: LinkAsk?
        let shown = expectation(description: "shown")
        service.showLink = { asked = $0; shown.fulfill() }
        // Asking changes nothing by itself.
        XCTAssertTrue(service.handle(Request(action: "link", project: "Shop", name: "My\nsite", claude: "chan_1")).ok)
        wait(for: [shown], timeout: 5)
        XCTAssertEqual(asked, LinkAsk(agentID: Agent.claude, agent: "Claude", id: "chan_1", name: "Mysite", project: "Shop"))
        XCTAssertEqual(service.book.links, []); XCTAssertFalse(list("chan_1").contains("Shop"))
        for bad in [Request(action: "link", name: "x"), Request(action: "link", name: "x", claude: "a b/c"), Request(action: "link", claude: "chan_1")] { XCTAssertFalse(service.handle(bad).ok) }

        try service.book.setGrant(agent: Agent.claude, project: project.id, environments: ["dev"])
        try service.book.link(ClaudeLink(id: "chan_1", name: "My site", project: shop.id), agent: Agent.claude, environments: ["prod"])
        XCTAssertTrue(list("chan_1").hasPrefix("This Claude project is linked to:\n- Shop: prod\n")); XCTAssertTrue(list("chan_1").contains("- Backend: dev"))
        for other in [nil, "chan_2"] { XCTAssertFalse(list(other).contains("linked")) }
        // Kept on disk. A link gives no access of its own, and one Claude project has one link.
        XCTAssertEqual(AgentBook(directory: dir).links.map(\.name), ["My site"])
        try service.book.setGrant(agent: Agent.claude, project: shop.id, environments: [])
        XCTAssertTrue(list("chan_1").contains("may not use it")); XCTAssertFalse(service.handle(Request(action: "secrets", project: "Shop", environment: "prod")).ok)
        try service.book.link(ClaudeLink(id: "chan_1", name: "My site", project: project.id), agent: Agent.claude, environments: ["dev"])
        XCTAssertEqual(service.book.links.count, 1); XCTAssertTrue(list("chan_1").contains("linked to:\n- Backend"))
        try service.book.unlink(id: "chan_1")
        XCTAssertFalse(list("chan_1").contains("linked"))
    }

    func testAgentImportsWithoutSeeingValues() throws {
        var asks: [ImportAsk] = []
        service.showImport = { asks.append($0); return true }
        try Data("NEW=made-up-new\nOTHER=made-up-other\n".utf8).write(to: dir.appendingPathComponent("a.env"))
        func ask(_ pointers: [Pointer], _ environment: String = "dev") -> Reply {
            var reply: Reply?
            let done = expectation(description: "answered")
            DispatchQueue.global().async { [service, dir] in reply = service!.handle(Request(action: "import", project: "Backend", environment: environment, folder: dir!.path, pointers: pointers)); done.fulfill() }
            wait(for: [done], timeout: 5)
            return reply!
        }
        let new = Pointer(name: "NEW", file: "a.env", key: "NEW")
        XCTAssertFalse(ask([new]).ok); XCTAssertEqual(asks.count, 0)
        try service.book.setGrant(agent: Agent.claude, project: project.id, environments: ["dev"])
        for bad in [[], [new, new], [Pointer(name: "API_KEY", file: "a.env", key: "NEW")], [Pointer(name: "1 x", file: "a.env")], [new, Pointer(name: "B", file: "a.env", key: "NOPE")]] {
            let reply = ask(bad)
            XCTAssertFalse(reply.ok); XCTAssertFalse(reply.message.contains("made-up"))
        }
        XCTAssertFalse(ask([new], "prod").ok); XCTAssertEqual(asks.count, 0)

        // A right and a wrong guess about a value get the same answer, and nothing is saved before the person approves.
        let right = ask([new, Pointer(name: "PART", file: "a.env", key: "OTHER", after: "made-")]), wrong = ask([new, Pointer(name: "PART", file: "a.env", key: "OTHER", after: "nope-")])
        XCTAssertTrue(right.ok); XCTAssertEqual(right.message, wrong.message); XCTAssertFalse(right.message.contains("made-up"))
        XCTAssertEqual(asks.map { $0.items.map(\.value) }, [["made-up-new", "up-other"], ["made-up-new", nil]])
        XCTAssertFalse(service.vault.secrets(project: project.id).contains { $0.name == "NEW" })
    }
}
