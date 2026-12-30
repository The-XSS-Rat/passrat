import XCTest
@testable import PassRat
@testable import PassRatCore

final class AgentViewsTests: AppCase {
    private func page() -> Stage { Stage(AgentsView(model: model)) }
    /// The environments an agent may use in a project, as the book keeps them.
    private func grants(_ agent: String) -> Set<String>? { service.book.agents.first { $0.name == agent }?.grants[project.id] }

    // MARK: Agents

    func testClaudeCanBeGivenAndTakenAwayAccessAtOnce() {
        let stage = page()
        XCTAssertTrue(stage.has("Not used for projects yet."))
        XCTAssertFalse(stage.buttons.contains { $0.words.contains("Remove…") }, "Claude itself can't be removed")
        stage.press("dev")
        XCTAssertEqual(grants("Claude"), ["dev"]); XCTAssertEqual(asked, ["let Claude use the secrets of Backend, dev"])
        stage.press("dev")
        XCTAssertTrue(grants("Claude")?.isEmpty ?? true, "taking access away needs no approval"); XCTAssertEqual(asked.count, 1)
    }

    func testAnAgentWhichWorkedSaysWhenItLastRan() throws {
        service.book.used(agent: Agent.claude)
        XCTAssertTrue(page().has("Last used"))
    }

    func testAnotherAgentIsRemovedOnlyAfterAsking() throws {
        _ = try service.book.add(name: "Deploy helper")
        let stage = page()
        stage.press("Remove…"); stage.press("Cancel")
        XCTAssertTrue(service.book.agents.contains { $0.name == "Deploy helper" })
        stage.press("Remove…")
        XCTAssertTrue(stage.has("Deploy helper can't use PassRat from now on."))
        stage.press("Remove")
        XCTAssertFalse(service.book.agents.contains { $0.name == "Deploy helper" })
    }

    func testLoginsForAnotherAgentNeedApprovalEachWay() throws {
        let helper = try service.book.add(name: "Deploy helper").agent
        let stage = page()
        stage.press("May list logins and ask to fill them")
        XCTAssertEqual(asked, ["let Deploy helper use your logins"])
        XCTAssertEqual(service.book.agents.first { $0.id == helper.id }?.logins, true)
        stage.press("May list logins and ask to fill them")
        XCTAssertEqual(service.book.agents.first { $0.id == helper.id }?.logins, false)
        XCTAssertEqual(asked.count, 1, "turning it off needs no approval")
    }

    func testAClaudeProjectLinkedToAProjectCanBeUnlinked() throws {
        try service.book.link(ClaudeLink(id: "chan_shop", name: "Shop", project: project.id), agent: Agent.claude, environments: ["dev"])
        model.reload()
        let stage = page()
        XCTAssertTrue(stage.has("Linked Claude projects")); XCTAssertTrue(stage.has("Shop uses Backend"))
        stage.press("Unlink")
        XCTAssertTrue(service.book.links.isEmpty); XCTAssertFalse(stage.has("Shop uses Backend"))
    }

    func testAnAllowedCommandCanBeStopped() throws {
        let command = try Command(["sh", "-c", "echo made-up"], folder: dir.path, path: "/bin")
        service.allowances.keep(.init(agent: Agent.claude, project: project.id, environment: "dev", secrets: ["API_KEY"], command: command), ["API_KEY": "made-up-value"])
        model.reload()
        let stage = page()
        XCTAssertTrue(stage.has("Allowed until")); XCTAssertTrue(stage.has(command.shown))
        stage.press("Stop")
        XCTAssertTrue(service.allowances.all.isEmpty)
    }

    // MARK: Requests from Claude

    func testAnAccessRequestIsAllowedOrDismissed() {
        let request = AccessAsk(agentID: Agent.claude, agent: "Claude", project: "Backend", environment: "prod", reason: "Check the live API")
        model.access = request
        let stage = page()
        XCTAssertTrue(stage.has("Claude asks for Backend, prod")); XCTAssertTrue(stage.has("Its reason: “Check the live API”"))
        stage.press("Don't Allow")
        XCTAssertNil(model.access)
        model.access = request; stage.settle()
        stage.press("Allow…")
        wait { model.access == nil }
        XCTAssertEqual(grants("Claude"), ["prod"]); XCTAssertEqual(asked, ["let Claude use the secrets of Backend, prod"])
    }

    func testAnAccessRequestForAProjectThatDoesNotExistCanOnlyBeDismissed() {
        model.access = AccessAsk(agentID: Agent.claude, agent: "Claude", project: "Nowhere", environment: "prod", reason: "")
        let stage = page()
        XCTAssertTrue(stage.has("You have no project and environment with those names."))
        XCTAssertFalse(stage.buttons.contains { $0.words.contains("Allow…") })
        stage.press("Don't Allow")
        XCTAssertNil(model.access)
    }

    func testAClaudeProjectIsLinkedToAPassRatProjectAfterAsking() {
        model.link = LinkAsk(agentID: Agent.claude, agent: "Claude", id: "chan_test", name: "My site", project: "backend")
        let stage = page()
        XCTAssertTrue(stage.has("Link the Claude project “My site”"))
        XCTAssertFalse(stage.isEnabled("Link…"), "no environment is ticked yet")
        stage.press("dev", at: 0)
        XCTAssertTrue(stage.isEnabled("Link…"))
        stage.press("Link…")
        wait { model.link == nil }
        XCTAssertEqual(service.book.links.map(\.id), ["chan_test"]); XCTAssertEqual(service.book.links.first?.project, project.id)
        XCTAssertEqual(asked, ["link My site to Backend"])
    }

    func testTheLinkCanGoToAnotherProject() throws {
        let other = try vault.addProject(name: "Other")
        model.reload()
        model.link = LinkAsk(agentID: Agent.claude, agent: "Claude", id: "chan_test", name: "My site", project: "backend")
        let stage = page()
        stage.pick("Other", from: "Backend")
        XCTAssertFalse(stage.isEnabled("Link…"), "the other project's environments start unticked")
        stage.press("prod", at: 0)
        stage.press("Link…")
        wait { model.link == nil }
        XCTAssertEqual(service.book.links.first?.project, other.id)
    }

    func testALinkRequestCanBeDeclined() {
        model.link = LinkAsk(agentID: Agent.claude, agent: "Claude", id: "chan_test", name: "My site", project: "backend")
        page().press("Not Now")
        XCTAssertNil(model.link); XCTAssertTrue(service.book.links.isEmpty)
    }

    func testALinkRequestNeedsAProjectFirst() throws {
        try vault.deleteProject(id: project.id)
        model.reload()
        model.link = LinkAsk(agentID: Agent.claude, agent: "Claude", id: "chan_test", name: "My site", project: "backend")
        let stage = page()
        XCTAssertTrue(stage.has("Make a project under Projects first. This box stays here."))
        XCTAssertTrue(stage.has("Make a project first, then choose here who may use it."))
        stage.press("Not Now")
        XCTAssertNil(model.link)
    }

    // MARK: Commands waiting for the person

    func testACommandWaitsForTheAnswer() throws {
        let command = try Command(["sh", "-c", "echo made-up"], folder: dir.path, path: "/bin")
        var answers: [RunAnswer] = []
        let stage = Stage(RunView(ask: RunAsk(agent: "Claude", project: "Backend", environment: "dev", names: ["API_KEY"], command: command, seconds: 120)) { answers.append($0) })
        XCTAssertTrue(stage.has("Claude wants to run a command with your secrets"))
        XCTAssertTrue(stage.has(command.shown)); XCTAssertTrue(stage.has(dir.path))
        XCTAssertTrue(stage.has("Backend, dev")); XCTAssertTrue(stage.has("API_KEY")); XCTAssertTrue(stage.has("120 seconds"))
        XCTAssertTrue(stage.has("PassRat hides them in the output"))
        stage.press("Allow for 1 Hour…"); stage.press("Allow Once…"); stage.press("Deny")
        XCTAssertEqual(answers, [.hour, .once, .deny])
    }

    func testAnAgentIsAddedAndItsTokenIsShownOnce() throws {
        let stage = Stage(AgentsView(model: model)); stage.press("Add Agent…"); try stage.sheet().close(with: "Cancel")
        stage.press("Add Agent…"); let form = try stage.sheet(); XCTAssertFalse(form.isEnabled("Add"))
        form.type(String(repeating: "a", count: 61), in: 0); form.press("Add"); XCTAssertTrue(form.has("Give the agent a name of at most 60 characters."))
        form.type("Backend helper", in: 0); form.press("Add"); XCTAssertTrue(form.wait { form.has("Connect Backend helper") })
        hurry(); form.press("Copy"); XCTAssertEqual(copied, [.currentHostOnly], "the token never goes to another device"); XCTAssertEqual(waited, [45])
        XCTAssertTrue(form.wait { Surroundings.board.string(forType: .string) == nil }, "and it doesn't stay on the clipboard"); Surroundings.pause = { $0 }
        form.press("Copy"); let command = try XCTUnwrap(Surroundings.board.string(forType: .string)); XCTAssertTrue(command.hasPrefix("claude mcp add passrat-backend-helper -e PASSRAT_AGENT=")); XCTAssertNotNil(Surroundings.board.data(forType: .init("org.nspasteboard.ConcealedType")))
        form.press("Copy", at: 1); let json = try XCTUnwrap(Surroundings.board.string(forType: .string)); XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(json.utf8)))
        form.close(with: "Done"); XCTAssertTrue(stage.wait { stage.has("Backend helper") }); XCTAssertFalse(stage.has("PASSRAT_AGENT"))
    }
}
