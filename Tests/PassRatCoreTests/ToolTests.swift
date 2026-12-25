import XCTest
@testable import PassRatCore

final class ToolTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    // MARK: Import

    func secrets(_ text: String) throws -> [String: String] {
        guard case .secrets(let found) = try Importer.read(Data(text.utf8), csv: false) else { return [:] }
        return Dictionary(uniqueKeysWithValues: found.items.map { ($0.name, $0.value) })
    }

    /// The same made-up values the way Keysquid 0.2.0 writes each of its formats.
    func testKeysquidFormats() throws {
        let values = ["API_KEY": "sk_made-up/1:2@x", "PEM": "-----A-----\nline \"two\"\n", "QUOTE": "it's $HOME `x` \\ #no", "EMOJI": "é 🐀 = :", "a.b-c": "1"]
        func json(_ text: String) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self) }
        let sorted = values.sorted { $0.key < $1.key }
        let plain = { (v: String) in v.range(of: "^[A-Za-z0-9_./:@-]*$", options: .regularExpression) != nil }
        XCTAssertEqual(try secrets(sorted.map { "\($0.key)=\(plain($0.value) ? $0.value : json($0.value))" }.joined(separator: "\n") + "\n"), values)
        XCTAssertEqual(try secrets(String(decoding: JSONSerialization.data(withJSONObject: values, options: .prettyPrinted), as: UTF8.self)), values)
        XCTAssertEqual(try secrets(sorted.map { "\($0.key): \(json($0.value))" }.joined(separator: "\n")), values)
        XCTAssertEqual(try secrets(sorted.map { "export \($0.key)='\($0.value.replacingOccurrences(of: "'", with: "'\\''"))'" }.joined(separator: "\r\n")), values)
        XCTAssertEqual(try secrets("# note\nA=1 # why\n\nB = \"two words\" # why\nC=a#b\n"), ["A": "1", "B": "two words", "C": "a#b"])
    }

    func testBadFilesAreRefusedWithoutShowingValues() throws {
        for (text, problem) in [("A=1\nhunter2 made-up\n", Importer.Problem.line(2)), ("A='open", .line(1)), ("{\"A\":{\"B\":1}}", .nested("A")), ("", .nothingFound),
                                ("{\"salt\":\"x\",\"ciphertext\":\"y\"}", .encrypted)] {
            XCTAssertThrowsError(try Importer.read(Data(text.utf8), csv: false), text) { XCTAssertEqual($0 as? Importer.Problem, problem); XCTAssertFalse($0.localizedDescription.contains("made-up")) }
        }
        guard case .secrets(let found) = try Importer.read(Data("A=1\nA=2\nE=\n1x=3\n".utf8), csv: false) else { return XCTFail() }
        XCTAssertEqual(found.items, [.init(name: "A", value: "2")]); XCTAssertEqual(found.left.map(\.what), ["A", "E", "1x"])
    }

    func testPasswordCSV() throws {
        let csv = "\u{feff}Name,URL,Username,Password,Notes,TOTP\r\nMail,https://mail.example/login,rat,\"a,\"\"b\"\"\nc\",,\r\nBank,https://bank.example,rat,pw,\"see, here\",x\r\nOld,http://plain.example,rat,pw,,\r\nNone,,rat,pw,,\r\nEmpty,https://e.example,rat,,,\r\n"
        guard case .logins(let found) = try Importer.read(Data(csv.utf8), csv: true) else { return XCTFail() }
        XCTAssertEqual(found.items, [.init(site: "https://mail.example", username: "rat", password: "a,\"b\"\nc"), .init(site: "https://bank.example", username: "rat", password: "pw"), .init(site: "name:None", username: "rat", password: "pw")])
        XCTAssertEqual(found.left.map(\.what), ["Old", "Empty"]); XCTAssertEqual(found.lostColumns, ["Notes", "TOTP"])
        XCTAssertThrowsError(try Importer.read(Data("a,b\n1,2".utf8), csv: true)) { XCTAssertEqual($0 as? Importer.Problem, .noColumns(["a", "b"])) }
    }

    func testNamesFromFiles() {
        for (file, project, environment) in [("backend.prod.env", "backend", "prod"), ("my-app-dev.json", "my-app", "dev"), (".env", "", "dev"), ("shop.env", "shop", "dev"), ("keysquid-export.yaml", "", "dev")] {
            let guess = Importer.guess(from: URL(fileURLWithPath: "/x/\(file)"))
            XCTAssertEqual(guess.project, project, file); XCTAssertEqual(guess.environment, environment, file)
        }
    }

    // MARK: Agents

    func testAgents() throws {
        let book = AgentBook(directory: dir)
        XCTAssertEqual(book.agent(token: nil)?.id, Agent.claude); XCTAssertEqual(book.agent(token: nil)?.grants, [:])
        let (agent, token) = try book.add(name: "CI helper")
        try book.setGrant(agent: agent.id, project: "p", environments: ["dev"])
        let again = AgentBook(directory: dir)
        XCTAssertEqual(again.agent(token: token)?.grants, ["p": ["dev"]]); XCTAssertEqual(again.agent(token: token)?.logins, false)
        XCTAssertNil(again.agent(token: token + "x"))
        XCTAssertFalse(String(decoding: try Data(contentsOf: dir.appendingPathComponent("agents.json")), as: UTF8.self).contains(token))
        try again.setGrant(agent: agent.id, project: "p", environments: [])
        XCTAssertEqual(again.agent(token: token)?.grants, [:])
        try again.remove(id: agent.id); XCTAssertNil(again.agent(token: token))
        try again.remove(id: Agent.claude); XCTAssertNotNil(again.agent(token: nil))
    }

    // MARK: Commands

    func run(_ script: String, _ secrets: [String: String] = [:], timeout: TimeInterval = 10) throws -> Runner.Result {
        try Runner.run(Command(["sh", "-c", script], folder: dir.path, path: "/usr/bin:/bin"), secrets: secrets, timeout: timeout)
    }

    func testCommandGetsSecretsAndHidesThem() throws {
        let value = "made-up /+\"key\" 123", pem = "made-up-line-one-xx\nmade-up-line-two-yy"
        let out = try run("printf '%s\\n' \"$KEY\"; printf %s \"$KEY\" | base64; printf %s \"$KEY\" | xxd -p; echo \"$PEM\" | tail -1; test \"$KEY\" = 'made-up /+\"key\" 123' && echo same; pwd; exit 3", ["KEY": value, "PEM": pem])
        XCTAssertEqual(out.status, 3); XCTAssertEqual(out.output, "[hidden]\n[hidden]\n[hidden]\n[hidden]\nsame\n\(dir.path)\n")
        XCTAssertEqual(Runner.hide([value], in: "a=made-up%20%2F%2B%22key%22%20123 \"made-up /+\\\"key\\\" 123\""), "a=[hidden] \"[hidden]\"")
    }

    func testCommandLimits() throws {
        let start = Date(), slow = try run("sleep 30 & sleep 30", timeout: 0.5)
        XCTAssertTrue(slow.timedOut); XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        // Something left running in the background doesn't keep it open, and doesn't survive.
        let left = try run("(sleep 3; touch late) & echo done")
        XCTAssertEqual(left.output, "done\n"); XCTAssertFalse(left.timedOut)
        XCTAssertLessThan(try run("yes | head -c 5000000").output.count, 210_000)
        for name in ["PATH", "NODE_OPTIONS", "GIT_SSH_COMMAND", "GIT_CONFIG_COUNT", "LD_PRELOAD"] { XCTAssertFalse(Runner.isAllowed(name), name) }; for name in ["GITHUB_TOKEN", "NODE_AUTH_TOKEN", "GIT_TOKEN"] { XCTAssertTrue(Runner.isAllowed(name), name) }; XCTAssertFalse(Runner.isAllowed("DYLD_INSERT_LIBRARIES")); XCTAssertTrue(Runner.isAllowed("API_KEY"))
        let env = try run("env; cat")
        XCTAssertFalse(env.output.contains("XCTest"), "the app's own environment stays out")
        XCTAssertThrowsError(try Command(["nope-made-up"], folder: dir.path, path: "/bin"))
        XCTAssertThrowsError(try Command(["ls"], folder: "/nope", path: "/bin"))
        XCTAssertEqual(try Command(["ls", "a b", "x\u{202e}y", "it's"], folder: dir.path, path: "/bin").shown, "/bin/ls 'a b' 'x\\u{202e}y' 'it'\\''s'")
        sleep(3); XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("late").path))
    }

    // MARK: R2 over the network, against a stand-in on this Mac that checks signatures

    func testR2Requests() throws {
        let server = Process(), out = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("r2/stand-in.py").path]
        server.standardOutput = out
        try server.run()
        defer { server.terminate() }
        let line = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(line) else { throw XCTSkip("needs python3 with botocore") }
        let place = R2Place(endpoint: URL(string: "http://127.0.0.1:\(port)")!, bucket: "passrat")
        let store = R2Store(place: place, key: R2Key(id: "test-id", secret: " test-secret\n"))
        try store.check()
        XCTAssertEqual(try store.names(), [])
        let name = "a_b.passrat-sync", data = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        XCTAssertNil(try store.read(name)); XCTAssertFalse(try store.has(name))
        try store.write(name, data)
        XCTAssertEqual(try store.read(name), data); XCTAssertEqual(try store.read(name), data, "second read uses the tag"); XCTAssertTrue(try store.has(name)); XCTAssertEqual(try store.names(), [name])
        try store.write(name, Data("new".utf8)); XCTAssertEqual(try store.read(name), Data("new".utf8))
        try store.delete(name); XCTAssertNil(try store.read(name))
        XCTAssertThrowsError(try store.read("moved")) { XCTAssertEqual($0 as? StoreProblem, .failed(307)) }
        XCTAssertThrowsError(try R2Store(place: place, key: R2Key(id: "test-id", secret: "wrong")).check()) { XCTAssertEqual($0 as? StoreProblem, .refused) }
        XCTAssertThrowsError(try R2Store(place: R2Place(endpoint: place.endpoint, bucket: "other"), key: R2Key(id: "test-id", secret: "test-secret")).check()) { XCTAssertEqual($0 as? StoreProblem, .noBucket) }
        XCTAssertThrowsError(try R2Store(place: R2Place(endpoint: URL(string: "http://127.0.0.1:1")!, bucket: "passrat"), key: R2Key(id: "a", secret: "b")).check()) { XCTAssertEqual($0 as? StoreProblem, .unreachable) }
    }

    // MARK: Secrets in files

    func testPointers() throws {
        func find(_ text: String, _ key: String?, after: String? = nil) throws -> String? { try Pointer(name: "X", file: "", key: key, after: after).find(in: text) }
        let lines = "# notes\nHOOK_A=https://x.example/a?b=c\nexport B='two words'\n- C: \"q\\\"q\"\ntoken = \"t\",\nD: plain # why\nE=1\nE=2\nF=\"open\nG=\n"
        for (key, value) in [("HOOK_A", "https://x.example/a?b=c"), ("B", "two words"), ("C", "q\"q"), ("token", "t"), ("D", "plain")] { XCTAssertEqual(try find(lines, key), value, key) }
        for (key, problem) in [("HOOK", Pointer.Problem.noKey), ("https", .noKey), ("E", .twice), ("F", .notOneValue), ("G", .notOneValue)] {
            XCTAssertThrowsError(try find(lines, key), key) { XCTAssertEqual($0 as? Pointer.Problem, problem, key) }
        }
        let json = #"{"servers":{"a.b":{"args":["-e","TOKEN=made-up"],"headers":{"Authorization":"Bearer made-up-2"}}},"n":5}"#
        XCTAssertEqual(try find(json, "servers.a.b.args.1", after: "TOKEN="), "made-up")
        XCTAssertEqual(try find(json, "servers.a.b.headers.Authorization", after: "Bearer "), "made-up-2"); XCTAssertEqual(try find(json, "n"), "5")
        XCTAssertThrowsError(try find(json, "servers")) { XCTAssertEqual($0 as? Pointer.Problem, .notOneValue) }
        XCTAssertThrowsError(try find(json, "servers.a.b.args.9")) { XCTAssertEqual($0 as? Pointer.Problem, .noKey) }
        XCTAssertEqual(try find("<token>made-up</token>", nil, after: "<token>"), "made-up"); XCTAssertEqual(try find(" made-up\n", nil), "made-up")
        // A wrong guess after a key says nothing.
        XCTAssertNil(try find("A=secret", "A", after: "sec-")); XCTAssertNil(try find(" \n", nil))
    }

    func testPointersOnlyReadNormalFiles() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("A=made-up\n".utf8).write(to: dir.appendingPathComponent("some.env"))
        XCTAssertEqual(try Pointer(name: "A", file: "some.env", key: "A").read(folder: dir.path), "made-up")
        XCTAssertEqual(try Pointer(name: "A", file: dir.appendingPathComponent("some.env").path, key: "A").read(folder: "/"), "made-up")
        try Data([0xff, 0xfe, 0]).write(to: dir.appendingPathComponent("bin")); try Data(count: 1_000_001).write(to: dir.appendingPathComponent("big"))
        XCTAssertEqual(mkfifo(dir.appendingPathComponent("pipe").path, 0o600), 0)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("link").path, withDestinationPath: NSHomeDirectory() + "/Library/Application Support/PassRat/vault.json")
        for (file, problem) in [("nope", Pointer.Problem.noFile), (".", .noFile), ("pipe", .noFile), ("/dev/zero", .noFile), ("bin", .notText), ("big", .tooLarge), ("link", .offLimits),
                                ("~/Library/Application Support/PassRat Release/signing-key.bin", .offLimits)] {
            XCTAssertThrowsError(try Pointer(name: "A", file: file).read(folder: dir.path), file) { XCTAssertEqual($0 as? Pointer.Problem, problem, file) }
        }
    }
}
