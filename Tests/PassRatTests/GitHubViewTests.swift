import XCTest
@testable import PassRat
@testable import PassRatCore

final class GitHubViewTests: AppCase {
    let hub = MadeUpGitHub()

    /// A model that knows the made-up token, unless told otherwise.
    private func makeModel(connected: Bool = true) -> GitHubModel {
        hub.token = connected ? MadeUpGitHub.token : nil
        return GitHubModel(service, directory: dir, outside: hub.outside)
    }
    private func page(_ github: GitHubModel) -> Stage { Stage(GitHubView(model: github, app: model)) }
    private var backend: GitHubPlace { GitHubPlace(repo: "rat/backend") }
    /// Checks the repos, and waits until GitHub has answered.
    private func check(_ github: GitHubModel, _ stage: Stage) { stage.press("Check My Repos"); stage.wait { !github.busy } }
    private func secret(_ name: String, ready: Bool = true, twoVersions: Bool = false) -> Secret {
        Secret(id: "id-\(name)", project: project.id, environment: "dev", name: name, savedOn: "made-up", savedAt: Date(), ready: ready, twoVersions: twoVersions, exposed: false, received: false)
    }

    // MARK: Connecting and disconnecting

    func testConnectingNeedsAGoodTokenAndKeepsItOnlyWhenAccepted() {
        let github = makeModel(connected: false)
        let stage = page(github)
        XCTAssertTrue(stage.has("Connect to GitHub")); XCTAssertFalse(stage.isEnabled("Connect"), "no token typed yet")
        stage.type("made_up_token_but_wrong", in: 0); XCTAssertTrue(stage.isEnabled("Connect"))
        stage.press("Connect"); stage.wait { !github.busy }
        XCTAssertFalse(github.connected); XCTAssertNil(hub.token); XCTAssertTrue(stage.has("doesn't accept"))
        stage.type(MadeUpGitHub.token, in: 0); stage.press("Connect"); stage.wait { github.connected }
        XCTAssertEqual(hub.token, MadeUpGitHub.token); XCTAssertTrue(stage.has("Check My Repos"))
        XCTAssertFalse(stage.has(MadeUpGitHub.token), "the box is emptied once the token is kept")
    }

    func testTheButtonsWaitWhileGitHubIsAsked() {
        let github = makeModel(connected: false)
        let stage = page(github)
        stage.type(MadeUpGitHub.token, in: 0)
        hub.gate = DispatchSemaphore(value: 0)
        stage.press("Connect"); stage.settle()
        XCTAssertTrue(github.busy); XCTAssertFalse(stage.isEnabled("Connect"))
        for _ in 0..<5 { hub.gate?.signal() }
        stage.wait { github.connected }
        XCTAssertTrue(github.connected)
    }

    func testDisconnectAsksFirstAndThenRemovesTheToken() {
        let github = makeModel()
        let stage = page(github)
        stage.press("Disconnect…"); stage.press("Cancel")
        XCTAssertTrue(github.connected); XCTAssertEqual(hub.token, MadeUpGitHub.token)
        stage.press("Disconnect…"); stage.press("Disconnect")
        XCTAssertFalse(github.connected); XCTAssertNil(hub.token)
        XCTAssertTrue(stage.has("Make a Token on GitHub")); XCTAssertTrue(stage.has("The token is gone from this Mac"))
    }

    func testTheDailyLookCanBeSwitchedOff() {
        let github = makeModel()
        let stage = page(github)
        XCTAssertTrue(github.book.daily)
        stage.press("After the first time, check once a day and tell me about new names")
        XCTAssertFalse(github.book.daily)
    }

    // MARK: Looking

    func testCheckingShowsWhatGitHubHasAndAddsTheMissingNamesAsEmptyEntries() throws {
        let github = makeModel()
        let stage = page(github)
        check(github, stage)
        XCTAssertTrue(stage.has("Your repos have 4 secrets.")); XCTAssertTrue(stage.has("rat/backend"))
        XCTAssertTrue(stage.isEnabled("Add 2 Empty Entries"))
        stage.press("Add 2 Empty Entries")
        XCTAssertEqual(vault.wanted().map(\.name), ["MAIL_KEY", "STRIPE_KEY"]); XCTAssertTrue(stage.has("Still empty (2)"))
        XCTAssertTrue(stage.has("Empty. Found in rat/backend on GitHub."))
        // An empty entry is filled in through the app, and removed here.
        var added: [String] = []
        model.addSecret = { project, environment, name in added = [project, environment, name] }
        stage.press("Add Value…")
        XCTAssertEqual(added, [project.id, "prod", "MAIL_KEY"])
        stage.press("Remove")
        XCTAssertEqual(vault.wanted().map(\.name), ["STRIPE_KEY"]); XCTAssertTrue(stage.has("Still empty (1)"))
        // A name that already has a value somewhere else can be ticked to be added.
        XCTAssertFalse(github.picked[backend]?.contains("API_KEY") == true)
        stage.press("API_KEY")
        XCTAssertTrue(github.picked[backend]?.contains("API_KEY") == true)
        stage.press("API_KEY")
        XCTAssertFalse(github.picked[backend]?.contains("API_KEY") == true)
    }

    func testARepoThatCannotBeReadIsListedWithTheReason() {
        hub.broken = ["rat/backend"]
        let github = makeModel()
        let stage = page(github)
        check(github, stage)
        XCTAssertTrue(stage.has("Your repos have 0 secrets."))
        stage.press("1 repo couldn't be read completely")
        XCTAssertTrue(stage.has("rat/backend: GitHub answered with error 500."))
    }

    func testEveryUnreadRepoIsListedInOrder() {
        hub.repos = ["rat/site", "rat/backend"]
        hub.broken = ["rat/backend", "rat/site"]
        let github = makeModel()
        let stage = page(github)
        check(github, stage)
        stage.press("2 repos couldn't be read completely")
        XCTAssertTrue(stage.has("rat/backend: GitHub answered with error 500.")); XCTAssertTrue(stage.has("rat/site: GitHub answered with error 500."))
    }

    func testTheProjectAndEnvironmentOfARepoCanBeChanged() {
        let github = makeModel()
        let stage = page(github)
        check(github, stage)
        github.targets[backend]?.project = nil
        github.targets[backend]?.environment = "qa"
        stage.settle()
        stage.pick("Backend", from: "New project Backend")
        XCTAssertEqual(github.targets[backend]?.project, project.id)
        XCTAssertEqual(github.targets[backend]?.environment, "dev", "an environment the project doesn't have is replaced by its first")
        stage.pick("prod", from: "dev")
        XCTAssertEqual(github.targets[backend]?.environment, "prod")
    }

    /// Two repos are looked at, and the second one is chosen before the first answers. Only the second one is shown.
    func testAnOlderAnswerDoesNotReplaceTheRepoChosenLater() {
        hub.repos = ["rat/backend", "rat/site"]
        let github = makeModel()
        let stage = sync(github, environment: "dev")
        stage.wait { github.repos != nil }
        hub.gate = DispatchSemaphore(value: 0)
        stage.pick("rat/backend", from: "Choose a repo")
        stage.pick("rat/site", from: "rat/backend")
        for _ in 0..<10 { hub.gate?.signal() }
        stage.wait { !github.busy && hub.paths.contains("/repos/rat/site/actions/secrets") }
        XCTAssertTrue(hub.paths.contains("/repos/rat/site/actions/secrets"), "the chosen repo is read")
        XCTAssertTrue(stage.has("rat/site"))
    }

    /// Only a repo that was chosen can be looked at, so an empty one gets no list.
    func testSendingToNoRepoSaysSoAndShowsNoList() {
        let github = makeModel()
        let there = GitHubBook.rows(vault.secrets(project: project.id, environment: "dev"), on: [], link: nil)
        let stage = sync(github, environment: "dev", rows: there, picked: Set(there.map(\.id)))
        stage.press("Update GitHub…")
        stage.wait { !github.busy }
        XCTAssertTrue(github.note.hasPrefix("Nothing was sent."))
        XCTAssertTrue(hub.puts.isEmpty)
    }

    // MARK: Sync to GitHub

    private func sync(_ github: GitHubModel, environment: String = "prod", repo: String = "", rows: [GitHubRow]? = nil, picked: Set<String> = [], opened: @escaping () -> Void = {}, closed: @escaping () -> Void = {}) -> Stage {
        let stage = Stage(GitHubPushView(model: github, project: project, environment: environment, openGitHub: opened, close: closed, repo: repo, rows: rows, picked: picked))
        // Opening the sheet asks GitHub for its repos, and the buttons wait for that.
        stage.wait { !github.busy }
        return stage
    }

    func testSyncNeedsAConnectionAndCanOpenGitHub() {
        var opened = false, closed = false
        let stage = sync(makeModel(connected: false), opened: { opened = true }, closed: { closed = true })
        XCTAssertTrue(stage.has("PassRat isn't connected to GitHub yet."))
        stage.press("Connect…")
        XCTAssertTrue(opened); XCTAssertTrue(closed)
    }

    func testSyncCloseLeavesWithoutSending() {
        var closed = false
        let stage = sync(makeModel(connected: false), closed: { closed = true })
        stage.press("Close")
        XCTAssertTrue(closed); XCTAssertTrue(hub.puts.isEmpty)
    }

    func testEachRowSaysWhatWouldHappen() {
        let rows = [("NEW_ONE", GitHubRow.State.new), ("CHANGED_ONE", .changed), ("SAME_ONE", .same), ("OTHER_ONE", .other), ("BAD-NAME", .badName), ("NOT_READY", .notReady)]
            .map { GitHubRow(secret: secret($0.0), state: $0.1) }
        let stage = sync(makeModel(), repo: "rat/backend", rows: rows, picked: ["id-NEW_ONE"])
        XCTAssertTrue(stage.has("New on GitHub")); XCTAssertTrue(stage.has("Changed here")); XCTAssertTrue(stage.has("Up to date"))
        XCTAssertTrue(stage.has("Already on GitHub")); XCTAssertTrue(stage.has("GitHub doesn't take this name")); XCTAssertTrue(stage.has("Needs a choice or approval here first"))
        XCTAssertFalse(stage.isEnabled("BAD-NAME"), "a name GitHub doesn't take can't be ticked")
        XCTAssertFalse(stage.has("GitHub can't show or give back the value you replace."))
        stage.press("OTHER_ONE")
        XCTAssertTrue(stage.has("GitHub can't show or give back the value you replace."), "replacing a value GitHub can't show is said first")
        stage.press("OTHER_ONE"); XCTAssertFalse(stage.has("GitHub can't show or give back the value you replace."))
        XCTAssertTrue(stage.isEnabled("Update GitHub…"))
        stage.press("NEW_ONE")
        XCTAssertFalse(stage.isEnabled("Update GitHub…"), "nothing ticked, nothing to send")
    }

    func testTickedSecretsGoAfterApprovalAndTheResultIsSaid() {
        let github = makeModel()
        let there = GitHubBook.rows(vault.secrets(project: project.id, environment: "dev"), on: [GitHubSecret(name: "DB_URL", updated: "t")], link: nil)
        let stage = sync(github, environment: "dev", repo: "rat/backend", rows: there, picked: Set(there.filter(\.isPicked).map(\.id)))
        XCTAssertTrue(stage.isEnabled("Update GitHub…"))
        stage.press("Update GitHub…")
        stage.wait { !github.busy && github.note.hasPrefix("GitHub has") }
        XCTAssertEqual(hub.puts, ["/repos/rat/backend/actions/secrets/API_KEY"])
        XCTAssertTrue(github.note.hasPrefix("GitHub has the new value in rat/backend"))
        XCTAssertEqual(service.log.all.last?.what, "Sent 1 of 1 secret to rat/backend on GitHub: API_KEY")
        XCTAssertEqual(asked, ["send 1 secret from Backend, dev, to rat/backend on GitHub"])
    }

    func testANotApprovedSendSaysSoAndChangesNothing() {
        approves = false
        let github = makeModel()
        let there = GitHubBook.rows(vault.secrets(project: project.id, environment: "dev"), on: [], link: nil)
        let stage = sync(github, environment: "dev", repo: "rat/backend", rows: there, picked: Set(there.filter(\.isPicked).map(\.id)))
        stage.press("Update GitHub…")
        XCTAssertEqual(github.note, "Not approved, so nothing was sent.")
        XCTAssertTrue(hub.puts.isEmpty)
    }

    func testTheRepoAndItsEnvironmentAreChosenFromLists() {
        hub.environments = ["dev", "prod"]
        let github = makeModel()
        let stage = sync(github, environment: "dev")
        stage.wait { github.repos != nil }
        stage.pick("rat/backend", from: "Choose a repo")
        stage.wait { !github.busy && hub.paths.contains { $0.hasSuffix("/environments") } }
        stage.settle()
        XCTAssertTrue(stage.has("API_KEY"))
        stage.pick("Only its environment dev", from: "The whole repo")
        stage.wait { !github.busy }
        XCTAssertTrue(stage.has("Only its environment dev"))
        XCTAssertTrue(stage.has("DB_URL"))
    }

    func testTheLastRepoAndEnvironmentUsedForAProjectComeBack() {
        hub.environments = ["dev", "prod"]
        let github = makeModel()
        github.book.link(GitHubPlace(repo: "rat/backend", environment: "dev"), project: project.id, environment: "dev")
        let stage = sync(github, environment: "dev")
        stage.wait { !github.busy && hub.paths.contains { $0.hasSuffix("/environments") } }
        stage.settle()
        XCTAssertTrue(stage.has("Only its environment dev"))
        XCTAssertTrue(stage.has("rat/backend"))
    }
}
