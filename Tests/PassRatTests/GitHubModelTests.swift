import CryptoKit
import XCTest
@testable import PassRat
@testable import PassRatCore

/// GitHub as a made-up place: every request is kept, nothing leaves this Mac, and the Keychain isn't used.
final class MadeUpGitHub {
    static let token = "made_up_token_for_tests"
    var token: String?
    var repos = ["rat/backend"], names = ["API_KEY", "DB_URL", "MAIL_KEY", "STRIPE_KEY"], environments: [String] = []
    /// Every request path, and the secrets that arrived.
    var paths: [String] = [], puts: [String] = []
    /// Secrets whose update GitHub answers with an error.
    var refuse: Set<String> = []
    /// Repos whose secret names GitHub can't list, so the look reports them as unread.
    var broken: Set<String> = []
    /// When set, each request waits for a signal first, so a test can act while GitHub is still busy.
    var gate: DispatchSemaphore?
    private let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()

    var outside: GitHubModel.Outside { GitHubModel.Outside(load: { self.token }, save: { self.token = $0 }, delete: { self.token = nil }, send: answer) }

    func answer(_ request: URLRequest) throws -> (status: Int, headers: [String: String], data: Data) {
        gate?.wait()
        let path = request.url!.path
        paths.append(path)
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token)" else { return (401, [:], Data()) }
        if request.httpMethod == "PUT" {
            let name = String(path.split(separator: "/").last ?? "")
            guard !refuse.contains(name) else { return (500, [:], Data()) }
            puts.append(path); return (204, [:], Data())
        }
        if request.httpMethod == "GET", path.hasSuffix("/secrets"), broken.contains(where: { path.hasPrefix("/repos/\($0)/") }) { return (500, [:], Data()) }
        let secrets = "{\"secrets\":[" + names.map { "{\"name\":\"\($0)\",\"updated_at\":\"t\"}" }.joined(separator: ",") + "]}"
        let text: String
        if path == "/user/repos" { text = "[" + repos.map { "{\"full_name\":\"\($0)\",\"private\":true}" }.joined(separator: ",") + "]" }
        else if path.hasSuffix("/environments") { text = "{\"environments\":[" + environments.map { "{\"name\":\"\($0)\"}" }.joined(separator: ",") + "]}" }
        else if path.hasSuffix("public-key") { text = "{\"key_id\":\"1\",\"key\":\"\(key)\"}" }
        else { text = secrets }
        return (200, [:], Data(text.utf8))
    }
}

final class GitHubModelTests: AppCase {
    let hub = MadeUpGitHub()

    /// A model that knows the token, unless told otherwise.
    private func makeModel(connected: Bool = true) -> GitHubModel {
        hub.token = connected ? MadeUpGitHub.token : nil
        return GitHubModel(service, directory: dir, outside: hub.outside)
    }
    private var backend: GitHubPlace { GitHubPlace(repo: "rat/backend") }
    /// The last look has been read in full, and it is the one with the repo's own secrets.
    private func looked(_ model: GitHubModel) throws -> GitHubFind {
        model.check(); wait { !model.busy }
        return try XCTUnwrap(model.look?.finds.first)
    }
    /// Sets the last look far enough back that the next one is due.
    private func lookWasLongAgo(told: [String] = []) throws {
        let list = told.map { "\"\($0)\"" }.joined(separator: ",")
        try Data("{\"links\":[],\"daily\":true,\"checked\":0,\"told\":[\(list)]}".utf8).write(to: dir.appendingPathComponent("github.json"))
    }

    // MARK: Keychain

    /// The test copy keeps its token under another name, so the app's token is never read or changed.
    func testTokenIsKeptInTheKeychainAndDeleted() throws {
        guard GitHubKeychain.load() == nil else { return XCTFail("a token already sits under the test name, so nothing was changed") }
        defer { GitHubKeychain.delete() }
        try GitHubKeychain.save("made_up_first"); XCTAssertEqual(GitHubKeychain.load(), "made_up_first")
        try GitHubKeychain.save("made_up_second"); XCTAssertEqual(GitHubKeychain.load(), "made_up_second", "a second save replaces the first")
        GitHubKeychain.delete(); XCTAssertNil(GitHubKeychain.load())
    }

    // MARK: Connecting

    func testATokenThatLooksWrongIsRefusedBeforeGitHubIsAsked() {
        let model = makeModel(connected: false)
        var accepted: Bool?
        model.connect("not a token!") { accepted = $0 }
        XCTAssertEqual(accepted, false)
        XCTAssertEqual(model.note, "That isn't a GitHub token. It starts with github_pat_ or ghp_.")
        XCTAssertTrue(hub.paths.isEmpty); XCTAssertNil(hub.token); XCTAssertFalse(model.connected)
    }

    func testATokenIsSavedOnlyWhenGitHubAcceptsIt() {
        let model = makeModel(connected: false)
        model.connect("made_up_token_but_wrong") { _ in }
        wait { !model.busy }
        XCTAssertNil(hub.token); XCTAssertFalse(model.connected); XCTAssertNil(model.repos)
        XCTAssertTrue(model.note.contains("doesn't accept"))
        var accepted: Bool?
        model.connect(" \(MadeUpGitHub.token)\n") { accepted = $0 }
        wait { model.connected }
        XCTAssertEqual(accepted, true); XCTAssertEqual(hub.token, MadeUpGitHub.token, "saved without the spaces and line end")
        XCTAssertEqual(model.repos, [GitHubRepo(name: "rat/backend", isPrivate: true)]); XCTAssertEqual(model.note, "")
    }

    func testTheRepoListLoadsOnceAndOnlyWhenConnected() {
        let off = makeModel(connected: false)
        off.loadRepos(); XCTAssertTrue(hub.paths.isEmpty); XCTAssertNil(off.repos)
        let on = makeModel()
        hub.repos = ["rat/backend", "rat/site"]
        on.loadRepos(); wait { on.repos != nil }
        XCTAssertEqual(on.repos?.map(\.name), ["rat/backend", "rat/site"])
        hub.paths = []; on.loadRepos(); XCTAssertTrue(hub.paths.isEmpty, "known already, so GitHub isn't asked again")
    }

    func testDisconnectDeletesTheTokenAndTheLinks() {
        let model = makeModel()
        model.book.link(backend, project: project.id, environment: "prod")
        model.disconnect()
        XCTAssertNil(hub.token); XCTAssertFalse(model.connected); XCTAssertTrue(model.book.links.isEmpty)
        XCTAssertTrue(model.note.hasPrefix("The token is gone from this Mac"))
    }

    func testALookWithoutATokenSaysSoAndFindsNothing() {
        let model = makeModel()
        hub.token = nil
        model.check(); wait { !model.busy }
        XCTAssertEqual(model.note, GitHubProblem.noToken.localizedDescription); XCTAssertNil(model.look); XCTAssertTrue(hub.paths.isEmpty)
    }

    func testOnlyOneLookRunsAtATime() {
        let model = makeModel()
        model.check(); model.check()
        wait { !model.busy }
        XCTAssertEqual(hub.paths.filter { $0 == "/user/repos" }.count, 1)
        XCTAssertNotNil(model.look)
    }

    /// The window was closed before GitHub answered, so nothing is reported to it.
    func testAModelThatIsGoneIsNotToldTheAnswer() {
        var model: GitHubModel? = makeModel(connected: false)
        var reported = false
        model?.connect(MadeUpGitHub.token) { _ in reported = true }
        model = nil
        wait { hub.token != nil }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(hub.token, MadeUpGitHub.token, "the token was still saved")
        XCTAssertFalse(reported)
    }

    // MARK: Looking

    func testARepoKeepsItsChoiceButAGoneProjectIsPickedAgain() {
        let model = makeModel()
        _ = try? looked(model)
        XCTAssertEqual(model.targets[backend]?.project, project.id)
        model.targets[backend] = GitHubModel.Target(project: project.id, name: "Other", environment: "dev")
        model.check(); wait { !model.busy }
        XCTAssertEqual(model.targets[backend], GitHubModel.Target(project: project.id, name: "Other", environment: "dev"), "the person's choice stays")
        model.targets[backend]?.project = "deleted-project"
        model.check(); wait { !model.busy }
        XCTAssertEqual(model.targets[backend]?.project, project.id, "a project that is gone is replaced")
    }

    func testMatchesOfAPlaceWithoutATargetAreNone() throws {
        let model = makeModel()
        let find = try looked(model)
        let ghost = GitHubFind(place: GitHubPlace(repo: "rat/ghost"), secrets: find.secrets)
        XCTAssertEqual(model.matches(ghost), [])
        XCTAssertEqual(model.matches(find).map(\.state), [.elsewhere("Backend, dev"), .elsewhere("Backend, dev"), .missing, .missing])
    }

    func testTickingAMissingNameUnticksIt() throws {
        let model = makeModel()
        let find = try looked(model)
        let mail = try XCTUnwrap(model.matches(find).first { $0.name == "MAIL_KEY" })
        XCTAssertTrue(model.isPicked(find.place, mail)); XCTAssertEqual(model.toAdd, 2)
        model.toggle(find.place, mail)
        XCTAssertFalse(model.isPicked(find.place, mail)); XCTAssertEqual(model.toAdd, 1)
        model.toggle(find.place, mail)
        XCTAssertTrue(model.isPicked(find.place, mail)); XCTAssertEqual(model.toAdd, 2)
    }

    // MARK: Adding empty entries

    func testEmptyEntriesNeedATargetForTheirPlace() throws {
        let model = makeModel()
        _ = try looked(model)
        model.targets = [:]
        model.addEmpty()
        XCTAssertEqual(model.note, "Added 0 empty entries. Fill them in above, or under Projects.")
        XCTAssertTrue(vault.wanted().isEmpty)
    }

    func testNothingPickedAddsNothingAndGivesTheRepoItsProjectByName() throws {
        let model = makeModel()
        let find = try looked(model)
        model.targets[backend]?.project = nil
        for match in model.matches(find) where model.isPicked(find.place, match) { model.toggle(find.place, match) }
        model.addEmpty()
        XCTAssertEqual(model.note, "Added 0 empty entries. Fill them in above, or under Projects.")
        XCTAssertTrue(vault.wanted().isEmpty)
        XCTAssertEqual(model.targets[backend]?.project, project.id, "a project with the repo's name is used")
    }

    func testAGoneProjectGivesAReasonAndAddsNothing() throws {
        let model = makeModel()
        _ = try looked(model)
        model.targets[backend]?.project = "ghost-project"
        model.addEmpty()
        XCTAssertEqual(model.note, PassRatError.notFound.localizedDescription)
        XCTAssertTrue(vault.wanted().isEmpty)
    }

    func testANewRepoGetsANewProjectWithItsEmptyEntries() throws {
        let model = makeModel()
        _ = try looked(model)
        model.targets[backend] = GitHubModel.Target(project: nil, name: "Fresh", environment: "prod")
        model.addEmpty()
        let fresh = try XCTUnwrap(vault.projects.first { $0.name == "Fresh" })
        XCTAssertEqual(vault.wanted(project: fresh.id).map(\.name), ["MAIL_KEY", "STRIPE_KEY"])
        XCTAssertEqual(vault.wanted(project: fresh.id).map(\.environment), ["prod", "prod"])
        XCTAssertEqual(model.targets[backend]?.project, fresh.id)
        XCTAssertEqual(model.book.links.first?.project, fresh.id)
        XCTAssertEqual(model.note, "Added 2 empty entries. Fill them in above, or under Projects.")
        XCTAssertEqual(model.toAdd, 0, "the names are there now, so none is left to add")
    }

    // MARK: Daily look

    func testTheDailyLookAsksOnlyAboutNamesNotTold() throws {
        try lookWasLongAgo()
        let first = makeModel()
        first.lookIfDue()
        wait { service.questions.all.count == 1 }
        XCTAssertEqual(service.questions.all.map(\.text), ["2 new secret names on GitHub aren't in PassRat yet. Open PassRat and choose GitHub to see which."])
        // A later look, with the same names still missing, says nothing new.
        var file = String(decoding: try Data(contentsOf: dir.appendingPathComponent("github.json")), as: UTF8.self)
        file = file.replacingOccurrences(of: "\"checked\":[0-9.]+", with: "\"checked\":0", options: .regularExpression)
        try Data(file.utf8).write(to: dir.appendingPathComponent("github.json"))
        let again = makeModel()
        again.lookIfDue()
        wait { !again.busy }
        XCTAssertEqual(service.questions.all.count, 1, "the same names were told already")
    }

    func testTheDailyLookDoesNothingWhenItIsSwitchedOff() {
        let model = makeModel()
        model.book.daily = false
        model.lookIfDue()
        XCTAssertFalse(model.busy); XCTAssertTrue(hub.paths.isEmpty)
    }

    /// Adds nothing by itself: the first look waits a minute, and the next one is a day later.
    func testStartingTheWatchAddsNothingByItself() {
        let model = makeModel()
        model.start()
        XCTAssertTrue(hub.paths.isEmpty); XCTAssertTrue(service.questions.all.isEmpty)
    }

    func testTheWatchLooksByItselfOnceADay() throws {
        hurry(); try lookWasLongAgo(); let model = makeModel(); model.start(); XCTAssertTrue(wait { !self.hub.paths.isEmpty && !model.busy }); XCTAssertFalse(model.book.isDue()); XCTAssertEqual(waited, [1800, 60])
    }

    // MARK: To GitHub

    func testEnvironmentsOfARepoComeFromGitHub() {
        let model = makeModel()
        hub.environments = ["dev", "prod"]
        var found: [String]?
        model.environments(of: "rat/backend") { found = $0 }
        wait { found != nil }
        XCTAssertEqual(found, ["dev", "prod"])
    }

    func testNothingIsSentWithoutSecrets() {
        let model = makeModel()
        var result: Bool?
        model.push([], of: project, "dev", to: backend) { result = $0 }
        XCTAssertNil(result); XCTAssertTrue(asked.isEmpty); XCTAssertTrue(hub.puts.isEmpty); XCTAssertFalse(model.busy)
    }

    func testSendingNeedsTheTokenAndSaysSo() {
        let model = makeModel()
        hub.token = nil
        var result: Bool?
        model.push(vault.secrets(project: project.id, environment: "dev"), of: project, "dev", to: backend) { result = $0 }
        wait { result != nil }
        XCTAssertEqual(result, false)
        XCTAssertTrue(model.note.hasPrefix("Nothing was sent. PassRat isn't connected"))
        XCTAssertEqual(asked.count, 1, "the person was asked before the token was needed"); XCTAssertTrue(hub.puts.isEmpty)
    }

    func testASecretGitHubRefusesIsNamedAndTheOthersStillGo() {
        let model = makeModel()
        hub.refuse = ["DB_URL"]
        var result: Bool?
        model.push(vault.secrets(project: project.id, environment: "dev"), of: project, "dev", to: backend) { result = $0 }
        wait { result != nil }
        XCTAssertEqual(result, false)
        XCTAssertEqual(model.note, "1 sent. Not sent: DB_URL (GitHub answered with error 500.)")
        XCTAssertEqual(hub.puts, ["/repos/rat/backend/actions/secrets/API_KEY"])
        XCTAssertEqual(service.log.all.last?.what, "Sent 1 of 2 secrets to rat/backend on GitHub: API_KEY")
        XCTAssertEqual(service.log.all.last?.ok, false)
    }

    func testEverySecretGitHubRefusesIsNamed() {
        let model = makeModel()
        hub.refuse = ["API_KEY", "DB_URL"]
        var result: Bool?
        model.push(vault.secrets(project: project.id, environment: "dev"), of: project, "dev", to: backend) { result = $0 }
        wait { result != nil }
        XCTAssertEqual(result, false)
        XCTAssertEqual(model.note, "0 sent. Not sent: API_KEY (GitHub answered with error 500.) DB_URL (GitHub answered with error 500.)")
        XCTAssertTrue(hub.puts.isEmpty)
        XCTAssertEqual(service.log.all.last?.what, "Sent 0 of 2 secrets to rat/backend on GitHub: ")
    }
}
