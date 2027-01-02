import CryptoKit
import XCTest
@testable import PassRatCore

/// The parts that go over the internet, against a made-up server on this Mac.
final class NetworkTests: XCTestCase {
    private var servers: [LocalServer] = []
    override func tearDown() { servers.forEach { $0.stop() }; servers = [] }
    private func serve(_ answer: @escaping (LocalServer.Request) -> LocalServer.Answer) throws -> LocalServer { let server = try LocalServer(answer); servers.append(server); return server }

    // MARK: GitHub

    func testGitHubRequest() throws {
        let server = try serve { $0.path == "/away" ? .redirect : .init(status: 201, headers: ["X-RateLimit-Remaining": "7"], body: Data("hello".utf8)) }
        var request = URLRequest(url: server.url.appendingPathComponent("here")); request.setValue("Bearer made-up", forHTTPHeaderField: "Authorization")
        let answer = try GitHub.overTheInternet(request)
        XCTAssertEqual(answer.status, 201); XCTAssertEqual(answer.data, Data("hello".utf8)); XCTAssertEqual(answer.headers["x-ratelimit-remaining"], "7")
        XCTAssertEqual(server.requests.first?.headers["authorization"], "Bearer made-up")
        XCTAssertEqual(try GitHub.overTheInternet(URLRequest(url: server.url.appendingPathComponent("away"))).status, 307)
        XCTAssertEqual(server.requests.map(\.path), ["/here", "/away"], "the token never follows to another address")
        XCTAssertThrowsError(try GitHub.overTheInternet(URLRequest(url: LocalServer.nobody))) { XCTAssertEqual($0 as? GitHubProblem, .unreachable) }
    }

    // MARK: The phone's push service

    func testPushRequest() throws {
        let server = try serve { $0.path == "/away" ? .redirect : .init(status: 201) }, service = PushService()
        XCTAssertEqual(service.send(URLRequest(url: server.url.appendingPathComponent("here"))), 201)
        XCTAssertEqual(service.send(URLRequest(url: server.url.appendingPathComponent("away"))), 307); XCTAssertEqual(server.requests.map(\.path), ["/here", "/away"])
        XCTAssertNil(service.send(URLRequest(url: LocalServer.nobody)))
    }

    // MARK: The Worker, as a member's device sees it

    func testWorkerLine() throws {
        let owner = UUID().uuidString.lowercased()
        let server = try serve { request in
            switch "\(request.method) \(request.path)" {
            case "POST /v1/redeem": return .json(#"{"token":"made-up-token","owner":"\#(owner)","proof":"\#(Data("proof".utf8).base64EncodedString())"}"#)
            case "GET /v1/files": return .json(#"{"files":[{"name":"a.bin","tag":"1","at":1798675200},{"name":"b.bin","tag":"2"}]}"#)
            case "GET /v1/files/a.bin": return .init(body: Data("content".utf8))
            case "GET /v1/files/b.bin": return .json(#"{"error":"not_found"}"#, status: 404)
            default: return .init(status: 204)
            }
        }
        let line = WorkerLine(base: server.url, agent: "PassRat made-up")
        let joined = try line.redeem(access: Data("access".utf8), device: "device-1")
        XCTAssertEqual(joined.token, "made-up-token"); XCTAssertEqual(joined.owner, owner); XCTAssertEqual(joined.proof, Data("proof".utf8))
        XCTAssertEqual(try line.files(token: "t").map { "\($0.name) \($0.tag) \(Int($0.at))" }, ["a.bin 1 1798675200", "b.bin 2 0"], "an older Worker doesn't say when")
        XCTAssertEqual(try line.file("a.bin", token: "t"), Data("content".utf8)); XCTAssertNil(try line.file("b.bin", token: "t"))
        try line.put(card: Data("card".utf8), token: "t"); try line.put(changes: Data("changes".utf8), token: "t")
        let asked = server.requests
        XCTAssertEqual(asked.map { "\($0.method) \($0.path)" }, ["POST /v1/redeem", "GET /v1/files", "GET /v1/files/a.bin", "GET /v1/files/b.bin", "PUT /v1/card", "PUT /v1/changes"])
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: asked[0].body), ["access": Data("access".utf8).base64EncodedString(), "device": "device-1"])
        XCTAssertNil(asked[0].headers["authorization"]); XCTAssertTrue(asked.dropFirst().allSatisfy { $0.headers["authorization"] == "Bearer t" && $0.headers["user-agent"] == "PassRat made-up" })
        XCTAssertEqual(asked[4].body, Data("card".utf8)); XCTAssertEqual(asked[5].body, Data("changes".utf8))
    }

    func testWorkerLineProblems() throws {
        var answer = LocalServer.Answer()
        let server = try serve { _ in answer }, line = WorkerLine(base: server.url, agent: "PassRat")
        for (next, problem) in [(.json(#"{"error":"cut_off"}"#, status: 401), .cutOff), (.json(#"{"error":"bad_serial"}"#, status: 403), .refused), (.init(status: 429), .slowDown), (.init(status: 401), .failed(401)),
                                (.init(status: 404), .failed(404)), (.init(status: 500), .failed(500)), (.redirect, .failed(307)), (.json("junk"), .failed(200))] as [(LocalServer.Answer, MemberProblem)] {
            answer = next
            XCTAssertThrowsError(try line.files(token: "t")) { XCTAssertEqual($0 as? MemberProblem, problem) }
        }
        XCTAssertFalse(server.requests.contains { $0.path == "/followed" })
        for junk in ["junk", #"{"token":"t","owner":"not an id","proof":""}"#] {
            answer = .json(junk); XCTAssertThrowsError(try line.redeem(access: Data(), device: "d"), junk) { XCTAssertEqual($0 as? MemberProblem, .failed(200)) }
        }
        // A Worker from before changes doesn't know that address.
        answer = .json(#"{"error":"not_found"}"#, status: 404)
        XCTAssertThrowsError(try line.put(changes: Data(), token: "t")) { XCTAssertEqual($0 as? MemberProblem, .oldWorker) }
        XCTAssertThrowsError(try WorkerLine(base: LocalServer.nobody, agent: "PassRat").files(token: "t")) { XCTAssertEqual($0 as? MemberProblem, .unreachable) }
    }

    // MARK: R2

    /// `ToolTests.testR2Requests` also checks the signature, but needs Python with botocore. This one always runs.
    func testR2Store() throws {
        let bucket = MadeUpBucket(); var odd: LocalServer.Answer?
        let server = try serve { odd ?? bucket.answer($0) }
        let place = R2Place(endpoint: server.url, bucket: "passrat"), store = R2Store(place: place, key: R2Key(id: "made-up", secret: "made-up"))
        XCTAssertEqual(try store.names(), []); XCTAssertNil(try store.read("a")); XCTAssertFalse(try store.has("a"))
        for name in ["a", "b", "c"] { try store.write(name, Data(name.utf8)) }
        XCTAssertEqual(try store.names(), ["a", "b", "c"]); XCTAssertTrue(try store.has("a"))
        XCTAssertEqual(try store.read("a"), Data("a".utf8)); XCTAssertEqual(try store.read("a"), Data("a".utf8), "the second time only the tag is compared")
        try store.delete("a"); XCTAssertNil(try store.read("a"))
        XCTAssertNoThrow(try store.check()); XCTAssertEqual(bucket.files.count, 2, "the check cleans up")
        bucket.broken = true; XCTAssertThrowsError(try store.check()) { XCTAssertEqual($0 as? StoreProblem, .notArrived) }
        for (next, problem) in [(.redirect, .failed(307)), (.init(status: 403), .refused), (.json("<Code>NoSuchBucket</Code>", status: 404), .noBucket), (.init(status: 503), .failed(503))] as [(LocalServer.Answer, StoreProblem)] {
            odd = next; XCTAssertThrowsError(try store.read("b")) { XCTAssertEqual($0 as? StoreProblem, problem) }
        }
        // A server that keeps giving the same next page doesn't keep PassRat busy forever.
        odd = .json("<Key>passrat/x</Key><NextContinuationToken>1</NextContinuationToken>"); XCTAssertEqual(try store.names(), ["x", "x"])
        XCTAssertFalse(server.requests.contains { $0.path == "/followed" }); XCTAssertTrue(server.requests.allSatisfy { $0.headers["authorization"]?.hasPrefix("AWS4-HMAC-SHA256 Credential=made-up/") == true })
        XCTAssertThrowsError(try R2Store(place: R2Place(endpoint: LocalServer.nobody, bucket: "passrat"), key: R2Key(id: "a", secret: "b")).names()) { XCTAssertEqual($0 as? StoreProblem, .unreachable) }
    }

    func testR2StoreForgetsWhatIsGone() throws {
        let bucket = MadeUpBucket(), server = try serve { bucket.answer($0) }, store = R2Store(place: R2Place(endpoint: server.url, bucket: "passrat"), key: R2Key(id: "made-up", secret: "made-up"))
        func comparesTag(_ name: String) throws -> Bool { XCTAssertEqual(try store.read(name), Data(name.utf8)); return server.requests.last?.headers["if-none-match"] != nil }
        for name in ["a", "b"] { try store.write(name, Data(name.utf8)); XCTAssertFalse(try comparesTag(name)); XCTAssertTrue(try comparesTag(name)) }
        // Another Mac or the Worker deletes one, and the next list drops it from memory.
        bucket.files["a"] = nil; XCTAssertEqual(try store.names(), ["b"]); bucket.files["a"] = Data("a".utf8)
        XCTAssertFalse(try comparesTag("a")); XCTAssertTrue(try comparesTag("b"), "what is still there stays")
    }

    /// Sync and mail use one store on several threads.
    func testR2StoreOnSeveralThreads() throws {
        let bucket = MadeUpBucket(), server = try serve { bucket.answer($0) }, store = R2Store(place: R2Place(endpoint: server.url, bucket: "passrat"), key: R2Key(id: "made-up", secret: "made-up"))
        let lock = NSLock(); var wrong = 0
        func everywhere(_ work: (String) throws -> Bool) {
            DispatchQueue.concurrentPerform(iterations: 12) { number in if (try? work("file-\(number)")) != true { lock.withLock { wrong += 1 } } }
        }
        everywhere { name in
            let data = Data(name.utf8); try store.write(name, data)
            let first = try store.read(name); _ = try store.names(); let second = try store.read(name)
            return first == data && second == data
        }
        // Apart, because the made-up list can't lose a file between two of its pages.
        everywhere { try store.delete($0); return try store.read($0) == nil }
        XCTAssertEqual(wrong, 0); XCTAssertEqual(bucket.files, [:])
    }
}
