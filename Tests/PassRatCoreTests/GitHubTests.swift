import CryptoKit
import LocalAuthentication
import XCTest
@testable import PassRatCore

/// GitHub as far as PassRat uses it, with made-up repos. It opens what it gets with its own key.
final class MadeUpGitHub {
    let key = Curve25519.KeyAgreement.PrivateKey(), token = "made_up_token_for_tests_only"
    var repos: [(name: String, push: Bool, archived: Bool)] = [("rat/shop", true, false), ("rat/old", true, true), ("other/lib", false, false), ("rat/site", true, false)]
    var environments = ["rat/shop": ["production", "eu/west 1"]]
    var secrets: [String: [String: (value: String, updated: String)]] = ["/repos/rat/shop/actions/secrets": ["STRIPE_KEY": ("theirs", "t0"), "DB_URL": ("theirs", "t0")],
                                                                        "/repos/rat/shop/environments/eu%2Fwest%201/secrets": ["REGION_KEY": ("theirs", "t0")]]
    var refuse: [String: Int] = [:], headers: [String: String] = [:], calls: [String] = [], clock = 0
    private let lock = NSLock()

    func send(_ request: URLRequest) throws -> (status: Int, headers: [String: String], data: Data) { try lock.withLock { try answer(request) } }
    private func answer(_ request: URLRequest) throws -> (status: Int, headers: [String: String], data: Data) {
        let url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!, path = url.percentEncodedPath, method = request.httpMethod!
        XCTAssertEqual(url.scheme, "https"); XCTAssertEqual(url.host, "api.github.com")
        calls.append("\(method) \(path)")
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)" else { return (401, [:], Data()) }
        if let status = refuse["\(method) \(path)"] ?? refuse[path] { return (status, headers, Data()) }
        func json(_ value: Any) throws -> (status: Int, headers: [String: String], data: Data) { (200, [:], try JSONSerialization.data(withJSONObject: value)) }
        let page = Int(url.queryItems?.first { $0.name == "page" }?.value ?? "1")!
        func part<T>(_ all: [T]) -> [T] { Array(all.dropFirst((page - 1) * 100).prefix(100)) }
        if path == "/user/repos" { return try json(part(repos).map { ["full_name": $0.name, "private": true, "archived": $0.archived, "permissions": ["push": $0.push]] as [String: Any] }) }
        if path.hasSuffix("/public-key") { return try json(["key_id": "k1", "key": key.publicKey.rawRepresentation.base64EncodedString()]) }
        if path.hasSuffix("/environments") { return try json(["environments": part(environments[path.split(separator: "/")[1...2].joined(separator: "/")] ?? []).map { ["name": $0] }]) }
        if method == "PUT" {
            let body = try JSONDecoder().decode([String: String].self, from: request.httpBody!), cut = path.lastIndex(of: "/")!
            XCTAssertEqual(body["key_id"], "k1")
            clock += 1
            let name = String(path[path.index(after: cut)...]).uppercased(), place = String(path[..<cut]), new = secrets[place]?[name] == nil
            secrets[place, default: [:]][name] = (try open(Data(base64Encoded: body["encrypted_value"]!)!), "t\(clock)")
            return (new ? 201 : 204, [:], Data())
        }
        if path.hasSuffix("/secrets") { return try json(["secrets": part((secrets[path] ?? [:]).sorted { $0.key < $1.key }).map { ["name": $0.key, "updated_at": $0.value.updated] }]) }
        return (404, [:], Data())
    }

    private func open(_ sealed: Data) throws -> String {
        let sender = Data(sealed.prefix(32)), box = [UInt8](sealed.dropFirst(32))
        let shared = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: sender)).withUnsafeBytes { [UInt8]($0) }
        let inner = Sodium.hsalsa(shared, [UInt8](repeating: 0, count: 16)), nonce = Sodium.blake2b([UInt8](sender + key.publicKey.rawRepresentation), length: 24)
        // Locking twice gives the text back. The tag is over what was locked, so lock that text again to compare it.
        let plain = Array(Sodium.box(Array(box.dropFirst(16)), nonce, inner).dropFirst(16))
        XCTAssertEqual(Sodium.box(plain, nonce, inner), box)
        return String(decoding: plain, as: UTF8.self)
    }
}

final class GitHubTests: XCTestCase {
    var root: URL!
    let ok = LAContext(), fake = MadeUpGitHub()
    var github: GitHub { GitHub(token: fake.token, send: fake.send) }

    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func open(_ name: String, _ key: SoftKey = SoftKey()) throws -> Vault {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try Vault(directory: dir, key: key, name: name)
    }

    /// Made with libsodium (PyNaCl), which also opened each of them.
    func testLocksLikeLibsodium() throws {
        let theirs = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(0..<32)), mine = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(100..<132))
        for (length, hash) in [
            (0, "de6236cf90f88eb610e340db458b61db538e6c24b2a4154ddddcba4b286fbfe9"),
            (1, "ae328c61d0945627aa62b829c2f0c2033876fb26c10f980ee03fed4afd38ef92"),
            (15, "8024c526ec5706d5ae1008f865803c6b71fe3ff6612445040a8129cfa7ed6291"),
            (16, "cc60ae613a4da71a36ecfd0cef0f0b3073f18797296545155a513c0e08754c70"),
            (31, "c8a28543c9b6a8f337f754bea1b2541c0d14d31c8fae21df542453018651960f"),
            (32, "b7e4530c1cb24d308a1592daff9ea91a7bd56cf66c501a00d97c5dc8d0cab1da"),
            (33, "7e2256f6f52a7b7605be00145c4e374c5aec4aa393ced9eb266d24f7727e8026"),
            (64, "6f51de894cee4a8e68088da85b91ac0c45da713a3b3045c0d29eccde4f8bc45f"),
            (65, "e62b084c7d953ec7c82c43ec279215d83eb4ea8894c81be02d2f470828a8dbec"),
            (1000, "66f0da72ec95a1be51ea625fa4ada3f1fd25f598cf5c60774fc6c522b29702df"),
            (49152, "e45dd4afc5115c68f943cd4f4a52fbeccbd8e6b225f9697b86dbca8b87849d27"),
        ] {
            let message = Data((0..<length).map { UInt8(($0 * 7 + length) & 255) })
            let sealed = try Sodium.seal(message, for: theirs.publicKey.rawRepresentation, using: mine)
            XCTAssertEqual(SHA256.hash(data: sealed).map { String(format: "%02x", $0) }.joined(), hash, "\(length)")
        }
        XCTAssertEqual(Sodium.blake2b((0..<129).map { UInt8($0) }, length: 24).map { String(format: "%02x", $0) }.joined(), "921c466b582e135fab21c8e052fe3715d9113bcd864276ba")
        XCTAssertNotEqual(try Sodium.seal(Data("a".utf8), for: theirs.publicKey.rawRepresentation), try Sodium.seal(Data("a".utf8), for: theirs.publicKey.rawRepresentation))
        XCTAssertThrowsError(try Sodium.seal(Data("a".utf8), for: Data(count: 32))); XCTAssertThrowsError(try Sodium.seal(Data("a".utf8), for: Data(count: 5)))
    }

    func testLooksThroughTheRepos() throws {
        let repos = try github.repos()
        XCTAssertEqual(repos.map(\.name), ["rat/shop", "rat/site"], "not archived ones, or ones it can't change")
        let look = try github.look(through: repos)
        XCTAssertEqual(look.finds.map(\.place.title), ["rat/shop", "rat/shop, eu/west 1"]); XCTAssertEqual(look.finds[0].secrets.map(\.name), ["DB_URL", "STRIPE_KEY"]); XCTAssertTrue(look.problems.isEmpty)
        // One repo that says no doesn't stop the rest, but a bad token does.
        fake.refuse = ["/repos/rat/site/actions/secrets": 403, "/repos/rat/shop/environments": 403]
        let partly = try github.look(through: repos)
        XCTAssertEqual(partly.finds.map(\.place.title), ["rat/shop"]); XCTAssertEqual(Set(partly.problems.keys), ["rat/shop", "rat/site"])
        fake.headers = ["x-ratelimit-remaining": "0"]
        XCTAssertThrowsError(try github.look(through: repos)) { XCTAssertEqual($0 as? GitHubProblem, .busy) }
        XCTAssertThrowsError(try GitHub(token: "wrong", send: fake.send).repos()) { XCTAssertEqual($0 as? GitHubProblem, .badToken) }
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("PUT") })
        // More than one page.
        fake.repos = (0..<250).map { ("rat/r\($0)", true, false) }; XCTAssertEqual(try github.repos().count, 250)
    }

    func testRefusesOddNames() {
        for name in ["../user", "rat/..", "rat", "rat/a/b", "rat/a?x", "rat/a b"] { XCTAssertThrowsError(try github.secrets(in: GitHubPlace(repo: name)), name) }
        for name in ["GITHUB_X", "github_x", "1A", "A-B", "A.B", "A/B", ""] { XCTAssertFalse(GitHubSecret.isName(name), name) }
        for token in ["", "short", "has a space in it, so not a token", "line\nbreak_line_break_line"] { XCTAssertFalse(GitHub.isToken(token)) }
        XCTAssertTrue(GitHub.isToken(fake.token)); XCTAssertTrue(fake.calls.isEmpty)
    }

    func testSendsAndKnowsWhatChanged() throws {
        let vault = try open("Pro"), book = GitHubBook(directory: root.appendingPathComponent("Pro")), place = GitHubPlace(repo: "rat/shop"), project = try vault.addProject(name: "Shop").id
        try vault.saveSecrets([.init(name: "STRIPE_KEY", value: "made-up-1"), .init(name: "MAIL_KEY", value: "made-up é\n2"), .init(name: "with-dash", value: "x"), .init(name: "twice", value: "x"), .init(name: "TWICE", value: "y")], project: project, environment: "prod")
        func rows() throws -> [String: GitHubRow] {
            let link = book.links.first { $0.place == place && $0.project == project && $0.environment == "prod" }
            return Dictionary(uniqueKeysWithValues: GitHubBook.rows(vault.secrets(project: project, environment: "prod"), on: try github.secrets(in: place), link: link).map { ($0.secret.name, $0) })
        }
        func push(_ names: [String]) throws -> (sent: Int, failed: [String: String]) {
            let secrets = vault.secrets(project: project, environment: "prod").filter { names.contains($0.name) }
            return try book.push(secrets, values: vault.openSecrets(ids: secrets.map(\.id), context: ok), to: place, project: project, environment: "prod", with: github)
        }
        XCTAssertEqual(try rows().mapValues(\.state), ["STRIPE_KEY": .other, "MAIL_KEY": .new, "with-dash": .badName, "twice": .badName, "TWICE": .badName])
        XCTAssertEqual(try rows().values.filter(\.isPicked).map(\.secret.name), ["MAIL_KEY"], "nothing on GitHub is replaced without a tick")
        XCTAssertEqual(try push(["STRIPE_KEY", "MAIL_KEY"]).sent, 2)
        let there = "/repos/rat/shop/actions/secrets"
        XCTAssertEqual(fake.secrets[there]?["STRIPE_KEY"]?.value, "made-up-1"); XCTAssertEqual(fake.secrets[there]?["MAIL_KEY"]?.value, "made-up é\n2"); XCTAssertEqual(fake.secrets[there]?["DB_URL"]?.value, "theirs")
        XCTAssertEqual(try rows()["STRIPE_KEY"]?.state, .same)
        try vault.saveSecrets([.init(name: "STRIPE_KEY", value: "made-up-3")], project: project, environment: "prod"); XCTAssertEqual(try rows()["STRIPE_KEY"]?.state, .changed)
        fake.secrets[there]?["STRIPE_KEY"] = ("someone else's", "later"); XCTAssertEqual(try rows()["STRIPE_KEY"]?.state, .other)
        // One that fails doesn't hide what did arrive.
        fake.refuse = ["PUT \(there)/MAIL_KEY": 403]
        let partly = try push(["STRIPE_KEY", "MAIL_KEY"]); XCTAssertEqual(partly.sent, 1); XCTAssertEqual(Set(partly.failed.keys), ["MAIL_KEY"])
        XCTAssertEqual(try rows()["STRIPE_KEY"]?.state, .same)
        try vault.saveSecrets([.init(name: "LARGE", value: String(repeating: "x", count: 48 * 1024 + 1))], project: project, environment: "prod"); XCTAssertEqual(try push(["LARGE"]).failed.count, 1)
        // The file next to the vault has names, never values, and is read back.
        let file = String(decoding: try Data(contentsOf: root.appendingPathComponent("Pro/github.json")), as: UTF8.self)
        XCTAssertTrue(file.contains("STRIPE_KEY")); XCTAssertFalse(file.contains("made-up")); XCTAssertFalse(file.contains(fake.token))
        XCTAssertEqual(GitHubBook(directory: root.appendingPathComponent("Pro")).links, book.links)
    }

    func testEnvironmentOfARepo() throws {
        let place = GitHubPlace(repo: "rat/shop", environment: "eu/west 1")
        XCTAssertEqual(try github.secrets(in: place).map(\.name), ["REGION_KEY"])
        try github.put("NEW_KEY", "made-up", in: place, key: github.publicKey(of: place))
        XCTAssertEqual(fake.secrets["/repos/rat/shop/environments/eu%2Fwest%201/secrets"]?["NEW_KEY"]?.value, "made-up")
    }

    func testEmptyNames() throws {
        let key = SoftKey(), vault = try open("Pro", key), project = try vault.addProject(name: "Shop").id
        try vault.saveSecrets([.init(name: "stripe_key", value: "x")], project: project, environment: "prod")
        XCTAssertEqual(try vault.addWanted(["STRIPE_KEY", "DB_URL", "MAIL_KEY"], project: project, environment: "prod", source: "rat/shop"), 2)
        XCTAssertEqual(try vault.addWanted(["DB_URL"], project: project, environment: "prod", source: "rat/shop"), 0)
        XCTAssertEqual(vault.wanted().map(\.name), ["DB_URL", "MAIL_KEY"])
        // An empty name is not a secret: nothing can open it, run with it or send it.
        XCTAssertEqual(vault.secrets(project: project).map(\.name), ["stripe_key"])
        XCTAssertEqual(try open("Pro", key).wanted().count, 2, "read back from the file")
        try vault.saveSecrets([.init(name: "DB_URL", value: "x")], project: project, environment: "prod"); XCTAssertEqual(vault.wanted().map(\.name), ["MAIL_KEY"])
        try vault.deleteSecret(id: vault.secrets(project: project).first { $0.name == "DB_URL" }!.id); XCTAssertEqual(vault.wanted().map(\.name), ["MAIL_KEY"])
        try vault.removeWanted(vault.wanted()[0]); XCTAssertNil(vault.contents.wanted)
        _ = try vault.addWanted(["A"], project: project, environment: "new", source: "rat/shop"); XCTAssertEqual(vault.project(id: project)?.environments.contains("new"), true)
        try vault.editProject(id: project, name: "Shop", environments: ["prod"]); XCTAssertTrue(vault.wanted().isEmpty)
        _ = try vault.addWanted(["A"], project: project, environment: "prod", source: "rat/shop"); try vault.deleteProject(id: project); XCTAssertNil(vault.contents.wanted)
    }

    func testOwnMacsGetEmptyNamesAndSerialKeysDont() throws {
        let bucket = MemoryStore(), r2 = R2Place(address: "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/passrat", bucket: "")!
        func mac(_ name: String) throws -> (vault: Vault, sharing: Sharing) {
            let vault = try open(name), sharing = Sharing(vault: vault, directory: root.appendingPathComponent(name), syncKey: P256.KeyAgreement.PrivateKey()) { _ in bucket }
            _ = try sharing.moveToCloud(r2, store: bucket, leaveOut: [], tidy: false)
            return (vault, sharing)
        }
        let pro = try mac("Pro"), project = try pro.vault.addProject(name: "Shop").id
        _ = try pro.vault.addWanted(["DB_URL", "MAIL_KEY"], project: project, environment: "prod", source: "rat/shop")
        let air = try mac("Air")
        func settle() { for _ in 0..<4 { pro.sharing.sync(); air.sharing.sync() } }
        settle()
        try pro.sharing.approve(XCTUnwrap(pro.sharing.state.found.first), context: ok); try air.sharing.approve(XCTUnwrap(air.sharing.state.found.first), context: ok); settle()
        XCTAssertEqual(air.vault.wanted().map(\.name), ["DB_URL", "MAIL_KEY"])
        // Filled in on one, gone on both.
        try air.vault.saveSecrets([.init(name: "DB_URL", value: "x")], project: project, environment: "prod"); settle()
        XCTAssertEqual(pro.vault.wanted().map(\.name), ["MAIL_KEY"]); XCTAssertEqual(pro.vault.contents.wanted?.count, 1)
        XCTAssertNotNil(pro.vault.shared.wanted)
        let person = Person(id: "p", name: "PC", publicKey: SoftKey().publicKey.x963Representation, syncKey: Data(), shared: [project], changedAt: Date(), changedOn: "x")
        XCTAssertNil(pro.vault.content(for: person, from: pro.vault.shared, me: pro.vault.thisMac(syncKey: Data())).wanted)
    }

    func testWhereNamesGo() throws {
        let vault = try open("Pro"), shop = try vault.addProject(name: "Shop").id, other = try vault.addProject(name: "Other", environments: ["main"]).id
        try vault.saveSecrets([.init(name: "stripe_key", value: "x")], project: shop, environment: "prod"); try vault.saveSecrets([.init(name: "DB_URL", value: "x")], project: other, environment: "main")
        _ = try vault.addWanted(["MAIL_KEY"], project: shop, environment: "prod", source: "rat/shop")
        XCTAssertTrue(vault.target(for: GitHubPlace(repo: "rat/shop"), links: []) == (shop, "Shop", "prod"))
        XCTAssertTrue(vault.target(for: GitHubPlace(repo: "rat/shop", environment: "Production"), links: []) == (shop, "Shop", "prod"))
        XCTAssertTrue(vault.target(for: GitHubPlace(repo: "rat/shop", environment: "eu/west 1"), links: []) == (shop, "Shop", "eu-west-1"))
        XCTAssertTrue(vault.target(for: GitHubPlace(repo: "rat/new"), links: []) == (nil, "new", "prod"))
        XCTAssertTrue(vault.target(for: GitHubPlace(repo: "rat/new"), links: [GitHubLink(place: GitHubPlace(repo: "rat/new"), project: other, environment: "main")]) == (other, "Other", "main"))
        XCTAssertEqual(vault.matches(["STRIPE_KEY", "MAIL_KEY", "DB_URL", "NEW"], project: shop, environment: "prod").map(\.state), [.filled, .empty, .elsewhere("Other, main"), .missing])
    }

    func testDailyCheckTellsOnce() {
        let book = GitHubBook(directory: root), now = Date()
        XCTAssertFalse(book.isDue(now), "not before the person did it once")
        XCTAssertEqual(book.checked(["a", "b"], at: now), ["a", "b"]); XCTAssertFalse(book.isDue(now.addingTimeInterval(3600))); XCTAssertTrue(book.isDue(now.addingTimeInterval(86401)))
        XCTAssertEqual(book.checked(["b", "c"], at: now), ["c"]); XCTAssertEqual(book.checked(["b", "c"], at: now), [])
        book.daily = false; XCTAssertFalse(book.isDue(now.addingTimeInterval(86401)))
    }
}
