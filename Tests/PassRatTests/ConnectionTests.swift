import XCTest
@testable import PassRat
@testable import PassRatCore

/// The private socket, and what Claude and Chrome are connected to. On a socket of its own, never the one of the real app.
final class ConnectionTests: AppCase {
    private func raw(_ use: (Int32) -> Void) {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0); defer { close(fd) }
        var place = sockaddr_un(); place.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &place.sun_path) { $0.copyBytes(from: Array(Socket.path.utf8)) }
        XCTAssertEqual(withUnsafePointer(to: &place) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }, 0)
        use(fd)
    }
    private func say(_ text: String) -> Reply? {
        var reply: Reply?
        raw { fd in _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }; reply = Socket.readLine(fd).flatMap { try? JSONDecoder().decode(Reply.self, from: $0) } }
        return reply
    }

    func testTheSocket() throws {
        XCTAssertNil(Socket.ask(Request(action: "list")), "nothing runs yet")
        var pids: [pid_t] = []; let lock = NSLock()
        XCTAssertTrue(Socket.serve { [service] request, pid in lock.withLock { pids.append(pid) }; return service!.handle(request) })
        var info = stat(); XCTAssertEqual(lstat(Socket.path, &info), 0); XCTAssertEqual(info.st_mode & 0o777, 0o600, "only this user can open it")
        XCTAssertEqual(Socket.ask(Request(action: "list"))?.logins?.count, 2); XCTAssertEqual(lock.withLock { pids }, [getpid()])
        XCTAssertFalse(Socket.serve { _, _ in Reply(ok: true, message: "") }, "a second PassRat doesn't take over")
        XCTAssertEqual(say("junk\n")?.message, "Bad request.")
        raw { _ in } // goes away without a word
        raw { fd in
            // Far too much without an end. PassRat stops reading instead of filling its memory.
            var on: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
            let part = [UInt8](repeating: 65, count: 100_000); var sent = 0
            while sent < 20_000_000 { let n = Darwin.write(fd, part, part.count); if n <= 0 { break }; sent += n }
            XCTAssertLessThan(sent, 20_000_000)
        }
        XCTAssertEqual(Socket.ask(Request(action: "list"))?.ok, true, "it still answers after all that")
    }

    func testOnlyWhatCanBeWrittenIsSent() {
        struct Never: Encodable { func encode(to encoder: Encoder) throws { throw CancellationError() } }
        var ends: [Int32] = [0, 0]; XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0)
        var on: Int32 = 1; setsockopt(ends[0], SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        Socket.send(ends[0], Never()); Socket.send(ends[0], "text"); XCTAssertEqual(Socket.readLine(ends[1]), Data("\"text\"".utf8))
        close(ends[1]); Socket.send(ends[0], "nobody listens"); close(ends[0])
    }

    /// Too many files are open for a moment: nothing gets in, and after that it works again.
    func testNoSocketWhenThereIsNoRoom() throws {
        XCTAssertTrue(Socket.serve { _, _ in Reply(ok: true, message: "still here") })
        let client = socket(AF_UNIX, SOCK_STREAM, 0); defer { close(client) }
        var place = sockaddr_un(); place.sun_family = sa_family_t(AF_UNIX); let path = Array(Socket.path.utf8); withUnsafeMutableBytes(of: &place.sun_path) { $0.copyBytes(from: path) }
        var old = rlimit(); XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &old), 0); var none = old; none.rlim_cur = 3; XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &none), 0)
        // A call that reaches PassRat while it can't open anything, and one that can't even be made.
        let status = withUnsafePointer(to: &place) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        let reply = Socket.ask(Request(action: "list")); usleep(150_000)
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &old), 0); XCTAssertEqual(status, 0); XCTAssertNil(reply)
        XCTAssertEqual(Socket.ask(Request(action: "list"))?.message, "still here")
        let folder = Socket.folder; Socket.folder = folder.appendingPathComponent(String(repeating: "x", count: 120)); defer { Socket.folder = folder }
        XCTAssertNil(Socket.ask(Request(action: "list"))); XCTAssertFalse(Socket.serve { _, _ in Reply(ok: true, message: "") }, "the address is too long")
    }

    func testPassRatIsStartedWhenItIsNotRunning() throws {
        var opened = 0
        XCTAssertEqual(MCP.send(Request(action: "list"), tries: 1) { opened += 1 }.code, "noApp"); XCTAssertEqual(opened, 1)
        XCTAssertEqual(MCP.send(Request(action: "list")).code, "noApp"); XCTAssertEqual(did, ["start"])
        let reply = MCP.send(Request(action: "list"), tries: 5) { XCTAssertTrue(Socket.serve { [service] request, _ in service!.handle(request) }) }
        XCTAssertEqual(reply.logins?.count, 2); XCTAssertEqual(MCP.send(Request(action: "list")).ok, true, "it runs already")
        let script = dir.appendingPathComponent("open"), said = dir.appendingPathComponent("said")
        try Data("#!/bin/sh\necho \"$@\" > '\(said.path)'\n".utf8).write(to: script); try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        MCP.launch(with: script.path, "/made up/PassRat.app"); wait { (try? String(contentsOf: said, encoding: .utf8)) == "-g /made up/PassRat.app\n" }
    }

    // MARK: Claude

    private func talk(_ messages: [[String: Any]]) throws -> [[String: Any]] {
        var lines = try messages.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }, said: [[String: Any]] = []
        MCP.run(read: { lines.isEmpty ? nil : lines.removeFirst() }) { data in XCTAssertEqual(data.last, 10); said.append(try! JSONSerialization.jsonObject(with: data) as! [String: Any]) }
        return said
    }

    func testClaudesConnection() throws {
        XCTAssertTrue(Socket.serve { [service] request, _ in service!.handle(request) })
        try vault.save(site: "name:Home Wi-Fi", username: "", password: "x")
        try vault.change { next in var other = next.logins[1]; other = SealedLogin(id: UUID().uuidString.lowercased(), site: other.site, username: other.username, savedOn: "Air", savedAt: Date(), seals: [:]); next.logins.append(other) }
        let said = try away { [self] in try! talk([["id": 1, "method": "initialize", "params": ["protocolVersion": "x"]], ["id": 2, "method": "initialize"], ["method": "notifications/initialized"], ["id": 3, "method": "ping"],
            ["id": 4, "method": "tools/list"], ["id": 5, "method": "made/up"], ["id": 6, "method": "tools/call", "params": ["name": "list_logins"]], ["id": 7, "method": "tools/call"]]) }
        XCTAssertEqual(said.compactMap { $0["id"] as? Int }, [1, 2, 3, 4, 5, 6, 7], "a message without an id gets no answer")
        XCTAssertEqual((said[0]["result"] as? [String: Any])?["protocolVersion"] as? String, "x"); XCTAssertEqual((said[1]["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertEqual((said[4]["error"] as? [String: Any])?["code"] as? Int, -32601)
        let text = try content(said[5]); XCTAssertTrue(text.text.contains("https://mail.example | rat@example.com")); XCTAssertTrue(text.text.contains("Home Wi-Fi (no website)"))
        XCTAssertTrue(text.text.contains("two passwords exist")); XCTAssertTrue(text.text.contains("waiting for approval on another Mac")); XCTAssertFalse(text.text.contains("pw-1"))
        XCTAssertEqual(try content(said[6]).isError, true)
    }
    private func content(_ message: [String: Any]) throws -> (text: String, isError: Bool) {
        let result = try XCTUnwrap(message["result"] as? [String: Any]), parts = try XCTUnwrap(result["content"] as? [[String: Any]])
        return (try XCTUnwrap(parts[0]["text"] as? String), result["isError"] as? Bool == true)
    }

    func testEveryToolAsksForTheRightThing() throws {
        var asked: [Request] = []; let lock = NSLock()
        XCTAssertTrue(Socket.serve { request, _ in lock.withLock { asked.append(request) }; return Reply(ok: true, message: "ok") })
        let all: [String: Any] = ["claude_project_id": "chan_1", "claude_project_name": "Site", "project": "Shop", "environment": "dev", "secrets": ["A"], "command": ["ls"], "seconds": 5, "name": "N", "reason": "why", "link": "l", "question": "q", "options": ["a", "b"], "thread": "t",
                                  "message": "m", "question_id": "id", "site": "s", "username": "u", "login_id": "i", "browser": "chrome", "recipient": "registers+a@hackxpert.com", "mail_id": "mm"]
        let names = try XCTUnwrap((try talk([["id": 1, "method": "tools/list"]])[0]["result"] as? [String: Any])?["tools"] as? [[String: Any]]).map { $0["name"] as! String }
        for name in names { _ = try talk([["id": name, "method": "tools/call", "params": ["name": name, "arguments": name == "import_secrets" ? ["project": "Shop", "environment": "dev", "secrets": [["name": "A", "file": "~/x", "key": "K", "after": "Bearer"], [:]]] : all]]]) }
        XCTAssertEqual(asked.map(\.action), ["list", "add", "fill", "projects", "link", "secrets", "run", "secret", "import", "access", "ask", "notify", "answer", "withdraw", "mails", "mail"]); XCTAssertEqual(names.count, 16)
        let run = try XCTUnwrap(asked.first { $0.action == "run" }); XCTAssertEqual(run.command, ["ls"]); XCTAssertEqual(run.names, ["A"]); XCTAssertEqual(run.seconds, 5); XCTAssertEqual(run.folder, FileManager.default.currentDirectoryPath)
        XCTAssertEqual(asked.first { $0.action == "import" }?.pointers, [Pointer(name: "A", file: "~/x", key: "K", after: "Bearer"), Pointer(name: "", file: "", key: nil, after: nil)])
        XCTAssertEqual(asked.first { $0.action == "fill" }?.id, "i"); XCTAssertEqual(asked.first { $0.action == "ask" }?.names, ["a", "b"])
        XCTAssertEqual(asked.first { $0.action == "mails" }?.name, "registers+a@hackxpert.com"); XCTAssertEqual(asked.first { $0.action == "mail" }?.id, "mm")
    }

    // MARK: Chrome

    private func chrome(_ messages: [Data], as caller: String = ChromeHost.extensionOrigin, _ send: @escaping (Request) -> Reply) throws -> [Reply] {
        let input = Pipe(), output = Pipe()
        messages.forEach { input.fileHandleForWriting.write($0) }; try input.fileHandleForWriting.close()
        ChromeHost.run(caller: caller, input: input.fileHandleForReading, output: output.fileHandleForWriting, send: send); try output.fileHandleForWriting.close()
        var data = try output.fileHandleForReading.readToEnd() ?? Data(), replies: [Reply] = []
        while data.count >= 4 { let size = Int(data.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }); replies.append(try JSONDecoder().decode(Reply.self, from: data.dropFirst(4).prefix(size))); data = Data(data.dropFirst(4 + size)) }
        return replies
    }
    private func framed(_ value: [String: Any]) throws -> Data { let body = try JSONSerialization.data(withJSONObject: value); return withUnsafeBytes(of: UInt32(body.count)) { Data($0) } + body }

    func testChromesConnection() throws {
        var asked: [Request] = []
        let send: (Request) -> Reply = { asked.append($0); return Reply(ok: true, message: $0.action) }
        let actions = ["match", "add", "fill", "assign", "create", "register", "passkeyCreate", "passkeyGet", "codes", "code", "linkCode", "siteCode", "list"]
        let replies = try chrome(actions.map { try framed(["action": $0, "site": "https://one.example", "id": "i", "username": "rat", "fields": ["email"], "mark": "m", "length": 20]) }, send)
        XCTAssertEqual(replies.map(\.message), actions.dropLast() + ["Unknown request."], "the list of all logins is not for a page"); XCTAssertFalse(replies.last!.ok)
        XCTAssertEqual(asked.map(\.action), Array(actions.dropLast())); XCTAssertTrue(asked.allSatisfy { $0.from == "Chrome" && $0.token == nil }); XCTAssertEqual(asked[2].browser, "chrome"); XCTAssertEqual(asked[3].length, 20)
        // The extension's own window also asks for these without a page. Nothing else may.
        asked = []; XCTAssertEqual(try chrome([framed(["action": "codes"]), framed(["action": "code", "id": "i"])], send).map(\.message), ["codes", "code"]); XCTAssertEqual(asked.map(\.site), [nil, nil])
        for action in ["match", "fill", "siteCode", "linkCode"] { XCTAssertEqual(try chrome([framed(["action": action, "id": "i"])], send).count, 0) }
        asked = []
        // Another extension, no words, half a message, and something far too large.
        XCTAssertEqual(try chrome([framed(["action": "match", "site": "x"])], as: "chrome-extension://other/", send).count, 0)
        for bad in [Data(), Data([1, 0]), Data([9, 0, 0, 0, 1]), Data([255, 255, 255, 255]), Data([2, 0, 0, 0]) + Data("[]".utf8)] { XCTAssertEqual(try chrome([bad], send).count, 0) }
        XCTAssertEqual(asked.count, 0)
    }

    // MARK: Started from the command line

    func testWhatItIsStartedFor() {
        var did: [String] = []
        func start(_ words: String..., ok: Bool = true) -> Int32? { Start.helper(["PassRat"] + words, mcp: { did.append("mcp") }, wait: { did.append("wait \($0)"); return ("made up", ok) }, chrome: { did.append($0) }) }
        XCTAssertEqual(start("mcp"), 0); XCTAssertEqual(start("wait", "x"), 0); XCTAssertEqual(start("wait", "x", ok: false), 1); XCTAssertEqual(start("chrome-extension://a/", "more"), 0)
        XCTAssertNil(start()); XCTAssertNil(start("wait")); XCTAssertNil(start("-NSDocumentRevisionsDebugMode", "YES"))
        XCTAssertEqual(did, ["mcp", "wait x", "wait x", "chrome-extension://a/"])
    }

    func testOnlyRealBrowsersStartTheHelper() {
        // This test wasn't started by Chrome, and no process has these numbers.
        var apple: SecRequirement?, other: SecRequirement?; SecRequirementCreateWithString("anchor apple generic" as CFString, [], &apple); SecRequirementCreateWithString("identifier \"made.up\"" as CFString, [], &other)
        XCTAssertTrue(Browser.fits(1, apple!), "macOS itself"); XCTAssertFalse(Browser.fits(1, other!)); XCTAssertFalse(Browser.fits(-1, apple!)); XCTAssertFalse(Browser.fits(1, nil))
        XCTAssertFalse(Browser.isHardened(-1)); _ = Browser.isHardened(getpid())
        for browser in Browser.allCases { XCTAssertFalse(browser.started(getpid())); XCTAssertFalse(browser.started(-1)) }
        XCTAssertEqual(Browser.allCases.map(\.title), ["Claude", "Google Chrome", "X mode"]); XCTAssertEqual(Browser.claude.filler.shellOrigins, ["https://claude.ai"]); XCTAssertEqual(Browser.chrome.filler.shellOrigins, [])
    }
}
