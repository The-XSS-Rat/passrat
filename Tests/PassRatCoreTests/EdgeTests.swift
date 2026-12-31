import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// Odd files, programs and answers, outside the vault.
final class EdgeTests: XCTestCase {
    var dir: URL!
    let ok = LAContext()
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).standardizedFileURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    @discardableResult
    func write(_ path: String, _ data: Data, mode: Int = 0o644) throws -> URL {
        let url = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url); try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }
    /// A file of that size that takes no room on the disk.
    func large(_ path: String, _ size: UInt64) throws -> URL {
        let url = try write(path, Data()), handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: size); try handle.close()
        return url
    }

    // MARK: Import

    private func secrets(_ text: String) throws -> Importer.Secrets {
        guard case .secrets(let found) = try Importer.read(Data(text.utf8), csv: false) else { throw CocoaError(.coderInvalidValue) }
        return found
    }
    private func logins(_ text: String) throws -> Importer.Logins {
        guard case .logins(let found) = try Importer.read(Data(text.utf8), csv: true) else { throw CocoaError(.coderInvalidValue) }
        return found
    }

    func testImportReadsAFile() throws {
        XCTAssertEqual(try Importer.read(write("a.env", Data("A=1".utf8))), .secrets(try secrets("A=1")))
        let csv = "url,username,password\none.example,rat,made-up"
        XCTAssertEqual(try Importer.read(write("a.CSV", Data(csv.utf8))), .logins(try logins(csv)))
        XCTAssertThrowsError(try Importer.read(large("big.env", 20_000_001))) { XCTAssertEqual($0 as? Importer.Problem, .tooLarge) }
        XCTAssertThrowsError(try Importer.read(write("bin.env", Data([0xff, 0xfe, 0])))) { XCTAssertEqual($0 as? Importer.Problem, .notText) }
    }

    func testImportOddSecrets() throws {
        let json = try secrets("\u{feff}{\"A\":12.5,\"B\":true,\"C\":false,\"D\":null}")
        XCTAssertEqual(json.items, [.init(name: "A", value: "12.5"), .init(name: "B", value: "true"), .init(name: "C", value: "false")]); XCTAssertEqual(json.left.map(\.what), ["D"])
        XCTAssertEqual(try secrets("A=1\n   ").items, [.init(name: "A", value: "1")])
        // Not quite JSON: only the escapes that people mean are taken.
        XCTAssertEqual(try secrets(#"A="a\qb \"c\" \\d\ne""#).items, [.init(name: "A", value: "a\\qb \"c\" \\d\ne")])
        for (text, line) in [("{\"A\":", 1), ("A=\"one\ntwo\"\nnonsense", 3), ("A='one'two", 1), ("A=1\nB='one' two", 2)] {
            XCTAssertThrowsError(try secrets(text), text) { XCTAssertEqual($0 as? Importer.Problem, .line(line), text) }
        }
    }

    func testImportOddLogins() throws {
        let found = try logins("""
        name,url,username,password
        Short,https://a.example,rat
        Long,https://a.example,\(String(repeating: "x", count: 201)),p
        Two,"https://one.example,https://two.example",rat,p
        Same,https://one.example,rat,p
        Other,https://one.example,rat,q
        """)
        XCTAssertEqual(found.items, [.init(site: "https://one.example", username: "rat", password: "p")])
        XCTAssertEqual(found.left.map(\.what), ["Row 2", "Long", "Two", "Other"], "a second line that is the same isn't worth telling")
        for (text, problem) in [("", .nothingFound), ("url,username,password", .nothingFound), ("url,username,password\na\"b,c,d", .line(2)), ("url,username,password\n\"open,c,d", .line(2))] as [(String, Importer.Problem)] {
            XCTAssertThrowsError(try logins(text), text) { XCTAssertEqual($0 as? Importer.Problem, problem, text) }
        }
    }

    // MARK: Secrets in files

    func testPointerOddFiles() throws {
        func find(_ text: String, _ key: String) throws -> String? { try Pointer(name: "X", file: "", key: key).find(in: text) }
        XCTAssertThrowsError(try find(#"{"a":"b"}"#, "a.b")) { XCTAssertEqual($0 as? Pointer.Problem, .noKey) }
        // The value is on the next lines.
        for start in ["|", ">-", "|2"] { XCTAssertThrowsError(try find("A: \(start)\n  made-up\n", "A"), start) { XCTAssertEqual($0 as? Pointer.Problem, .notOneValue) } }
        XCTAssertEqual(try find("A=>made|up", "A"), ">made|up")
        let locked = try write("locked.env", Data("A=1".utf8), mode: 0)
        XCTAssertThrowsError(try Pointer(name: "A", file: locked.path, key: "A").read(folder: "/")) { XCTAssertEqual($0 as? Pointer.Problem, .noFile) }
    }

    // MARK: Commands

    func testOddCommands() throws {
        func problem(_ words: [String]) -> Command.Problem? { do { _ = try Command(words, folder: dir.path, path: "/bin"); return nil } catch { return error as? Command.Problem } }
        XCTAssertEqual(problem([]), .notFound("")); XCTAssertEqual(problem([""]), .notFound(""))
        XCTAssertEqual(problem(["ls", String(repeating: "x", count: 4000)]), .tooLong); XCTAssertEqual(problem(["ls", "a\0b"]), .tooLong)
        XCTAssertEqual(try Command(["ls", "a\nb"], folder: dir.path, path: "/bin").shown, "/bin/ls 'a\\nb'")
        // A secret may take the place of a usual setting.
        let out = try Runner.run(Command(["sh", "-c", "echo $LANG"], folder: dir.path, path: "/bin"), secrets: ["LANG": "nl"], timeout: 10); XCTAssertEqual(out.output, "nl\n")
        try write("broken", Data("not a program".utf8), mode: 0o755)
        XCTAssertThrowsError(try Runner.run(Command(["./broken"], folder: dir.path, path: ""), secrets: [:], timeout: 10)) { XCTAssertEqual(($0 as? POSIXError)?.code, .ENOEXEC) }
    }

    func testNothingRunsWithPassRatsPermissions() throws {
        let command = try Command(["touch", "started"], folder: dir.path, path: "/usr/bin"), file = dir.appendingPathComponent("started").path
        XCTAssertThrowsError(try Runner.run(command, secrets: [:], timeout: 10, disclaimer: "made_up_function")) { XCTAssertEqual(($0 as? POSIXError)?.code, .ENOTSUP) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file), "when they can't be taken away, it doesn't start")
        XCTAssertEqual(try Runner.run(command, secrets: [:], timeout: 10).status, 0); XCTAssertTrue(FileManager.default.fileExists(atPath: file))
    }

    func testNoRoomForAnotherPipe() throws {
        let command = try Command(["true"], folder: dir.path, path: "/usr/bin")
        var old = rlimit(); getrlimit(RLIMIT_NOFILE, &old)
        var few = old; few.rlim_cur = 0
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &few), 0)
        let result = Result { try Runner.run(command, secrets: [:], timeout: 10) }
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &old), 0)
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual(($0 as? POSIXError)?.code, .EMFILE) }
        XCTAssertEqual(try Runner.run(command, secrets: [:], timeout: 10).status, 0)
    }

    // MARK: Claude's command

    func testClaudeThatDoesNotWork() throws {
        let app = dir.appendingPathComponent("Applications/PassRat.app")
        var installer = Installer(app: app, home: dir); installer.programs = []
        XCTAssertNil(installer.findClaude()); XCTAssertFalse(installer.connectClaude())
        let claude = try write(".local/bin/claude", Data("not a program".utf8), mode: 0o755)
        XCTAssertFalse(installer.connectClaude())
        try write(".local/bin/claude", Data("#!/bin/sh\nexec sleep 30\n".utf8), mode: 0o755)
        let start = Date(); XCTAssertFalse(installer.connectClaude(patience: 0.2)); XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        // Connected already, so Claude isn't started.
        try write(".claude.json", JSONSerialization.data(withJSONObject: ["mcpServers": ["passrat": ["command": app.path + "/Contents/MacOS/PassRat", "args": ["mcp"]]]]))
        try write(".local/bin/claude", Data("#!/bin/sh\ntouch \"$HOME/started\"\n".utf8), mode: 0o755)
        XCTAssertTrue(installer.connectClaude()); XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("started").path)); XCTAssertEqual(installer.findClaude(), claude)
    }

    // MARK: Updates

    func testUpdateOddities() throws {
        let key = P256.Signing.PrivateKey(), empty = Data([0x50, 0x4b, 5, 6]) + Data(count: 18), zip = Data([0]) + empty
        for (file, build) in [(Data("junk".utf8), 1), (zip, 0), (zip, 99_999_999_999)] { XCTAssertThrowsError(try Update.seal(zip: file, build: build) { try key.signature(for: $0) }) { XCTAssertEqual($0 as? Update.Problem, .wrongApp) } }
        let update = try Update(file: Update.seal(zip: zip, build: 2) { try key.signature(for: $0) }, key: key.publicKey), nowhere = URL(fileURLWithPath: "/dev/null/PassRat.app")
        let own = try XCTUnwrap(Update.ownRequirement())
        XCTAssertThrowsError(try update.unpack(toReplace: nowhere, requirement: own)) { XCTAssertEqual($0 as? Update.Problem, .cantReplace) }
        // The new one is thrown away when it can't be put in place.
        let new = try write("new/PassRat.app/file", Data("x".utf8)).deletingLastPathComponent()
        XCTAssertThrowsError(try Update.replace(nowhere, with: new)) { XCTAssertEqual($0 as? Update.Problem, .cantReplace) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("new").path))
        XCTAssertNil(Update.ownRequirement(SecCSFlags(rawValue: 1 << 30)))
        XCTAssertTrue([0, 10].contains(Update.ownTeam().count), "a team has ten characters, and a test may have none")
    }

    func testUpdateFinderOddFiles() throws {
        let drive = dir.appendingPathComponent("drive"), finder = UpdateFinder(key: P256.Signing.PrivateKey().publicKey, build: 1)
        _ = try large("drive/PassRat big.zip", UInt64(Update.largest) + 1); try write("drive/PassRat locked.zip", Data("x".utf8), mode: 0)
        XCTAssertTrue(finder.look(in: [drive]).refused.isEmpty)
        let look = finder.look(in: [drive]); XCTAssertNil(look.found); XCTAssertEqual(look.refused.map(\.file.lastPathComponent), ["PassRat big.zip"]); XCTAssertEqual(look.refused.map(\.problem), [.notSigned])
        XCTAssertTrue(finder.look(in: [drive]).refused.isEmpty, "told once")
    }

    // MARK: Agents

    func testAgentsRefuseOddNames() throws {
        let book = AgentBook(directory: dir)
        XCTAssertThrowsError(try book.add(name: " ")) { XCTAssertEqual($0 as? PassRatError, .badProjectName) }
        for link in [ClaudeLink(id: "a b", name: "Shop", project: "p"), ClaudeLink(id: "chan_1", name: "", project: "p")] {
            XCTAssertThrowsError(try book.link(link, agent: Agent.claude, environments: ["dev"])) { XCTAssertEqual($0 as? PassRatError, .badProjectName) }
        }
        XCTAssertTrue(book.links.isEmpty); XCTAssertEqual(book.agents.count, 1)
    }

    func testActivityLog() {
        let log = ActivityLog(directory: dir)
        var changes = 0; log.changed = { changes += 1 }
        log.add(Activity(agent: "Claude", what: String(repeating: "x", count: 600), ok: true)); XCTAssertEqual(log.all.map(\.what.count), [500])
        XCTAssertEqual(ActivityLog(directory: dir).all.map(\.id), log.all.map(\.id), "read back from the file")
        log.clear(); XCTAssertEqual(log.all, []); XCTAssertEqual(ActivityLog(directory: dir).all, []); XCTAssertEqual(changes, 2)
    }

    // MARK: GitHub

    func testGitHubOddAnswers() throws {
        let fake = MadeUpGitHub(), github = GitHub(token: fake.token, send: fake.send), place = GitHubPlace(repo: "rat/shop"), key = try github.publicKey(of: place)
        func problem(_ work: () throws -> Void) -> GitHubProblem? { do { try work(); return nil } catch { return error as? GitHubProblem } }
        XCTAssertThrowsError(try github.put("A-B", "x", in: place, key: key)) { XCTAssertEqual($0 as? PassRatError, .badSecretName) }
        for bad in ["not base64!", Data(count: 5).base64EncodedString(), Data(count: 32).base64EncodedString()] {
            XCTAssertEqual(problem { try github.put("A", "x", in: place, key: .init(key_id: "k", key: bad)) }, .unexpected, bad)
        }
        for (status, expected) in [(429, .busy), (301, .notFound), (404, .notFound), (500, .failed(500))] as [(Int, GitHubProblem)] {
            fake.refuse = ["/user/repos": status]; XCTAssertEqual(problem { _ = try github.repos() }, expected)
        }
        XCTAssertEqual(problem { _ = try GitHub(token: "t") { _ in (200, [:], Data("junk".utf8)) }.repos() }, .unexpected)
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("PUT") })
    }

    func testGitHubStopsAskingAfterAFinalProblem() {
        var calls = 0; let lock = NSLock()
        let github = GitHub(token: "t") { _ in lock.withLock { calls += 1 }; return (401, [:], Data()) }
        XCTAssertThrowsError(try github.look(through: (0..<200).map { GitHubRepo(name: "rat/r\($0)", isPrivate: true) })) { XCTAssertEqual($0 as? GitHubProblem, .badToken) }
        XCTAssertLessThan(calls, 200)
    }

    func testGitHubBookOddities() throws {
        let vault = try Vault(directory: dir, key: SoftKey(), name: "Pro"), book = GitHubBook(directory: dir), fake = MadeUpGitHub(), github = GitHub(token: fake.token, send: fake.send)
        XCTAssertNil(book.checked); let now = Date(); _ = book.checked([], at: now); XCTAssertEqual(book.checked, now)
        let project = try vault.addProject(name: "Shop"), other = try vault.addProject(name: "Other"), place = GitHubPlace(repo: "rat/shop")
        try vault.saveSecrets([.init(name: "A", value: "1"), .init(name: "B", value: "2"), .init(name: "C", value: "3")], project: project.id, environment: "prod")
        let all = vault.secrets(project: project.id).sorted { $0.name < $1.name }
        // A gets no value, B meets GitHub's limit, and C isn't tried any more.
        fake.refuse = ["PUT /repos/rat/shop/actions/secrets/B": 429]
        let out = try book.push(all, values: ["B": "2", "C": "3"], to: place, project: project.id, environment: "prod", with: github)
        XCTAssertEqual(out.sent, 0); XCTAssertEqual(out.failed, ["A": PassRatError.emptySecret.localizedDescription, "B": GitHubProblem.busy.localizedDescription, "C": GitHubProblem.busy.localizedDescription])
        XCTAssertFalse(fake.calls.contains { $0.hasSuffix("/C") }); XCTAssertTrue(book.links.isEmpty)
        // One that another Mac still has to seal for this one can't be sent.
        try vault.change { $0.secrets[0].seals = [:] }
        XCTAssertEqual(GitHubBook.rows(vault.secrets(project: project.id), on: [], link: nil).map(\.state), [.notReady, .new, .new])
        // A repo whose other environment goes to a project with another name.
        let link = GitHubLink(place: GitHubPlace(repo: "rat/site", environment: "live"), project: other.id, environment: "prod")
        XCTAssertEqual(vault.target(for: GitHubPlace(repo: "rat/site"), links: [link]).project, other.id)
    }

    // MARK: Cryptography

    func testSharedSecretOfZeros() {
        XCTAssertThrowsError(try Sodium.notEmpty([UInt8](repeating: 0, count: 32))); XCTAssertEqual(try Sodium.notEmpty([0, 1]), [0, 1])
    }

    func testPairingRefusesABadKey() {
        func mac(_ id: String, _ key: Data) -> Mac { Mac(id: id, name: id, publicKey: key, syncKey: P256.KeyAgreement.PrivateKey().publicKey.x963Representation) }
        for bad in ["a", "b"] {
            let good = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
            let one = Pairing(me: mac("a", bad == "a" ? Data("junk".utf8) : good)), two = Pairing(me: mac("b", bad == "b" ? Data("junk".utf8) : good))
            for _ in 0..<5 { one.step([two.card]); two.step([one.card]) }
            XCTAssertEqual((bad == "a" ? two : one).matches.count, 0); XCTAssertEqual((bad == "a" ? one : two).matches.count, 1)
        }
    }
}
