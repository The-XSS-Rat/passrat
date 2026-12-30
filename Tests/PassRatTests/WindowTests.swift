import CryptoKit
import LocalAuthentication
import SwiftUI
import XCTest
@testable import PassRat
@testable import PassRatCore

final class WindowTests: AppCase {
    private let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    /// The main window with its sections, for the parts that are shown above the sections.
    private func mainView() -> MainView {
        let share = ShareModel(Sharing(vault: vault, directory: dir, syncKey: P256.KeyAgreement.PrivateKey()))
        let join = JoinModel(Member(directory: dir, vault: vault, syncKey: P256.KeyAgreement.PrivateKey(), tokens: MemberKeychain(), files: true) { _ in fatalError("not joined") })
        let setup = SetupModel(Installer(app: dir.appendingPathComponent("PassRat.app"), home: dir))
        return MainView(model: model, share: share, join: join, setup: setup, allowFilling: {})
    }

    // MARK: The model

    func testAFailedChangeIsSaidAndAGoodOneClearsIt() {
        model.attempt { throw PassRatError.notFound }
        XCTAssertEqual(model.note, PassRatError.notFound.localizedDescription)
        model.attempt { }
        XCTAssertEqual(model.note, "")
    }

    func testAnApprovalRunsOnlyWhenTheMacSaysYes() {
        var kept = false
        approves = false
        model.approve("keep the password") { _ in XCTFail("nothing runs without approval") }
        wait { model.note == PassRatError.notApproved.localizedDescription }
        XCTAssertEqual(asked, ["keep the password"])
        approves = true
        model.approve("keep it") { _ in kept = true }
        wait { kept }
        XCTAssertEqual(model.note, "")
    }

    func testAValueIsShownOnlyAfterApprovalAndAFailureIsSaid() {
        var shown: (String, String)?
        model.reveal = { shown = ($0, $1) }
        approves = false
        model.show("the password") { _ in "made-up-value" }
        wait { model.note == "Not approved." }
        XCTAssertNil(shown, "nothing is shown without approval")
        approves = true
        model.show("the password") { _ in throw PassRatError.secretNotFound }
        wait { model.note == PassRatError.secretNotFound.localizedDescription }
        XCTAssertNil(shown)
        model.show("the password") { _ in "made-up-value" }
        wait { shown != nil }
        XCTAssertEqual(shown?.0, "the password"); XCTAssertEqual(shown?.1, "made-up-value")
    }

    func testACopiedValueIsOnThisMacsClipboardAndMarkedConcealed() {
        approves = false
        model.copy("the password") { _ in "made-up-value" }
        wait { model.note == "Not approved." }
        XCTAssertNil(Surroundings.board.string(forType: .string), "a refused copy leaves the clipboard alone")
        approves = true
        model.copy("the password") { _ in "made-up-value" }
        wait { model.note.hasPrefix("Copied for 45 seconds") }
        XCTAssertEqual(Surroundings.board.string(forType: .string), "made-up-value")
        XCTAssertEqual(Surroundings.board.string(forType: concealed), "")
    }

    /// The window was closed, so its changes don't reach it any more.
    func testAWindowThatIsGoneIsNoLongerTold() throws {
        var gone: AppModel? = AppModel(service, github: model.github)
        gone = nil
        try service.book.setGrant(agent: Agent.claude, project: project.id, environments: ["dev"])
        XCTAssertNil(gone)
    }

    /// The window that is open follows the book: a removed grant drops its commands, and a new command shows at once.
    func testAGrantRemovedDropsTheCommandsItAllowed() throws {
        let live = AppModel(service, github: model.github)
        let command = try Command(["sh", "-c", "echo made-up"], folder: dir.path, path: "/bin")
        try service.book.setGrant(agent: Agent.claude, project: project.id, environments: ["dev"])
        service.allowances.keep(.init(agent: Agent.claude, project: project.id, environment: "dev", secrets: ["API_KEY"], command: command), ["API_KEY": "made-up-value"])
        wait { live.allowed.count == 1 }
        XCTAssertEqual(live.allowed.count, 1)
        try service.book.setGrant(agent: Agent.claude, project: project.id, environments: [])
        wait { live.allowed.isEmpty }
        XCTAssertTrue(service.allowances.all.isEmpty)
    }

    func testTheWindowSaysWhatHappenedAndClearsIt() {
        model.note = "Something went wrong here."
        let stage = Stage(mainView())
        XCTAssertTrue(stage.has("Something went wrong here."))
        stage.press("OK")
        XCTAssertEqual(model.note, "")
    }

    func testTheVaultChangeIsSeenWhenItIsAnnounced() {
        let stage = Stage(mainView())
        let before = model.projects.count
        _ = try? vault.addProject(name: "Late")
        stage.settle()
        XCTAssertEqual(model.projects.count, before, "nothing reloads until the change is announced")
        NotificationCenter.default.post(name: .vaultChanged, object: nil)
        stage.wait { model.projects.count == before + 1 }
        XCTAssertEqual(model.projects.count, before + 1)
    }

    // MARK: Generating

    func testAGeneratedValueIsLongAndUsesEachKindOfCharacter() {
        var made: [String] = []
        let stage = Stage(GenerateButton { made.append($0) })
        XCTAssertFalse(stage.has("24 random characters are filled in."))
        stage.press("Generate")
        XCTAssertEqual(made.count, 1)
        let value = made.first ?? ""
        XCTAssertEqual(value.count, 24)
        XCTAssertTrue(value.contains(where: { "ABCDEFGHJKLMNPQRSTUVWXYZ".contains($0) }))
        XCTAssertTrue(value.contains(where: { "abcdefghijkmnopqrstuvwxyz".contains($0) }))
        XCTAssertTrue(value.contains(where: { "23456789".contains($0) }))
        XCTAssertTrue(value.contains(where: { "-_.!".contains($0) }))
        XCTAssertFalse(value.contains(where: { "0O1lI".contains($0) }), "look-alikes are left out")
        XCTAssertTrue(stage.has("24 random characters are filled in."))
    }

    func testTheWindowStartsAsLargeAsTheScreenAllows() {
        XCTAssertEqual(startSize(in: NSSize(width: 2000, height: 1000)), NSSize(width: 1100, height: 720))
        XCTAssertEqual(startSize(in: NSSize(width: 800, height: 500)), NSSize(width: 800, height: 500))
    }

    func testAWindowAroundAViewTakesTheSizeGiven() {
        let sized = makeWindow(Text("made-up"), size: NSSize(width: 300, height: 200))
        XCTAssertEqual(sized.contentLayoutRect.size, NSSize(width: 300, height: 200))
        XCTAssertNotNil(sized.contentViewController)
        XCTAssertNotNil(makeWindow(Text("made-up")).contentViewController)
    }

    func testTheLengthOfAGeneratedValueCanBeChosen() {
        XCTAssertEqual(GenerateButton.make(40).count, 40)
    }

    // MARK: Logins

    func testTheLoginsCanBeSearched() {
        let stage = Stage(LoginsView(model: model))
        XCTAssertTrue(stage.has("https://mail.example")); XCTAssertTrue(stage.has("https://bank.example"))
        stage.type("bank", in: 0)
        XCTAssertTrue(stage.has("https://bank.example")); XCTAssertFalse(stage.has("https://mail.example"))
    }

    func testAPasswordIsShownOrCopiedAfterApproval() {
        let stage = Stage(LoginsView(model: model))
        stage.type("mail", in: 0)
        var shown: (String, String)?
        model.reveal = { shown = ($0, $1) }
        stage.press("Show…")
        wait { shown != nil }
        XCTAssertEqual(shown?.0, "the password of rat@example.com on https://mail.example"); XCTAssertEqual(shown?.1, "pw-1")
        stage.press("Copy…")
        wait { model.note.hasPrefix("Copied") }
        XCTAssertEqual(Surroundings.board.string(forType: .string), "pw-1")
    }

    func testALoginIsDeletedOnlyAfterConfirming() throws {
        let stage = Stage(LoginsView(model: model))
        stage.type("bank", in: 0)
        stage.press("Delete…"); XCTAssertTrue(stage.has("This can't be undone.")); stage.press("Cancel")
        XCTAssertEqual(vault.list().count, 2)
        stage.press("Delete…"); stage.press("Delete")
        XCTAssertEqual(vault.list().map(\.site), ["https://mail.example"])
    }

    func testWithoutLoginsOrPasskeysTheWindowSaysSo() throws {
        for login in vault.list() { try vault.delete(id: login.id) }
        model.reload()
        XCTAssertTrue(Stage(LoginsView(model: model)).has("No logins yet"))
    }

    func testAPasskeyIsListedSearchedAndDeletedAfterConfirming() throws {
        _ = try vault.makePasskey(PasskeyAsk(site: "passkey.example", challenge: "bWFkZS11cA", account: "YWNjb3VudA", username: "rat@example.com"), page: "https://passkey.example/login")
        model.reload()
        let stage = Stage(LoginsView(model: model))
        XCTAssertTrue(stage.has("passkey.example")); XCTAssertTrue(stage.has("rat@example.com, passkey"))
        stage.type("bank", in: 0)
        XCTAssertFalse(stage.has("passkey.example"), "a search leaves out passkeys that don't match")
        stage.type("", in: 0)
        stage.press("Delete…"); XCTAssertTrue(stage.has("on all your Macs")); stage.press("Cancel")
        XCTAssertEqual(vault.passkeys.count, 1)
        stage.press("Delete…"); stage.press("Delete")
        XCTAssertTrue(vault.passkeys.isEmpty)
    }

    // MARK: Projects

    func testWithoutProjectsTheWindowSaysSo() throws {
        try vault.deleteProject(id: project.id)
        model.reload()
        XCTAssertTrue(Stage(ProjectsView(model: model)).has("No projects yet"))
    }

    func testTheProjectsWindowShowsTheChosenProjectAndCancelSavesNothing() {
        model.project = project.id
        let stage = Stage(ProjectsView(model: model))
        XCTAssertTrue(stage.has("API_KEY"))
        let form = Stage(ProjectForm(model: model, project: nil))
        form.type("Never saved", in: 0)
        form.press("Cancel")
        XCTAssertNil(vault.projects.first { $0.name == "Never saved" })
    }

    func testANewProjectTakesItsNameAndEnvironments() throws {
        let stage = Stage(ProjectForm(model: model, project: nil))
        XCTAssertTrue(stage.has("New project")); XCTAssertFalse(stage.isEnabled("Save"), "a name is needed")
        stage.type("Staging area", in: 0); stage.type("dev, qa", in: 1)
        stage.press("Save")
        let made = try XCTUnwrap(vault.projects.first { $0.name == "Staging area" })
        XCTAssertEqual(made.environments, ["dev", "qa"]); XCTAssertEqual(model.project, made.id)
    }

    func testAProjectCanBeRenamedButNotLeftWithoutItsSecrets() throws {
        let stage = Stage(ProjectForm(model: model, project: project))
        XCTAssertTrue(stage.has("Edit project"))
        stage.type("Backend renamed", in: 0); stage.type("dev, staging", in: 1)
        stage.press("Save")
        XCTAssertEqual(vault.project(id: project.id)?.name, "Backend renamed")
        XCTAssertEqual(vault.project(id: project.id)?.environments, ["dev", "staging"])
        stage.type("staging", in: 1); stage.press("Save")
        XCTAssertTrue(stage.has("dev still has secrets. Delete those first."))
        XCTAssertEqual(vault.project(id: project.id)?.environments, ["dev", "staging"], "nothing changed")
    }

    func testAProjectNameThatIsTakenIsSaid() throws {
        _ = try vault.addProject(name: "Taken")
        let stage = Stage(ProjectForm(model: model, project: nil))
        stage.type("taken", in: 0); stage.press("Save")
        XCTAssertTrue(stage.has(PassRatError.projectExists.localizedDescription))
    }

    func testAProjectShowsItsSecretsAndCanBeUsedInEveryWay() {
        var added: [String] = [], sentValue: String?, shown: (String, String)?, edited = false
        model.addSecret = { project, environment, name in added = [project, environment, name] }
        model.sendOnce = { source in if case .value(_, let read) = source { sentValue = try? read(LAContext()) } }
        model.reveal = { shown = ($0, $1) }
        let stage = Stage(ProjectView(model: model, project: project, edit: { edited = true }, environment: "dev"))
        XCTAssertTrue(stage.has("API_KEY")); XCTAssertTrue(stage.has("DB_URL"))
        stage.press("Edit…"); XCTAssertTrue(edited)
        stage.type("DB", in: 0); XCTAssertFalse(stage.has("API_KEY")); stage.type("", in: 0)
        stage.press("Copy…")
        wait { model.note.hasPrefix("Copied") }
        XCTAssertEqual(Surroundings.board.string(forType: .string), "made-up-value")
        stage.press("Show…", at: 0)
        wait { shown != nil }
        XCTAssertEqual(shown?.0, "API_KEY from Backend, dev"); XCTAssertEqual(shown?.1, "made-up-value")
        stage.press("Send Once…", at: 0); XCTAssertEqual(sentValue, "made-up-value")
        stage.press("Replace…", at: 0); XCTAssertEqual(added, [project.id, "dev", "API_KEY"])
        stage.press("Add Secret…"); XCTAssertEqual(added, [project.id, "dev", ""])
        XCTAssertTrue(stage.isEnabled("Sync to GitHub…")); XCTAssertTrue(stage.isEnabled("From Logins…"))
    }

    /// A name GitHub has that has no value yet is listed with the project's secrets, as empty.
    func testAnEmptyEntryIsListedInItsEnvironment() throws {
        _ = try vault.addWanted(["MAIL_KEY"], project: project.id, environment: "dev", source: "rat/backend")
        model.reload()
        let stage = Stage(ProjectView(model: model, project: project, edit: {}, environment: "dev"))
        XCTAssertTrue(stage.has("MAIL_KEY")); XCTAssertTrue(stage.has("Empty. Found in rat/backend on GitHub."))
        stage.type("MAIL", in: 0); XCTAssertFalse(stage.has("API_KEY"))
    }

    func testTheFilesOfAProjectAreShownBySegment() {
        let stage = Stage(ProjectView(model: model, project: project, edit: {}, environment: "dev"))
        stage.press("Files (0)")
        XCTAssertTrue(stage.has("Up to 45 MB each. Agents can't use files."))
        XCTAssertFalse(stage.has("API_KEY"))
    }

    func testASecretIsDeletedOnlyAfterConfirming() {
        let stage = Stage(ProjectView(model: model, project: project, edit: {}, environment: "dev"))
        stage.press("Delete…", at: 1); XCTAssertTrue(stage.has("This can't be undone.")); stage.press("Cancel")
        XCTAssertEqual(vault.secrets(project: project.id, environment: "dev").count, 2)
        stage.press("Delete…", at: 1); stage.press("Delete")
        XCTAssertEqual(vault.secrets(project: project.id, environment: "dev").count, 1)
    }

    func testAnEnvironmentWithoutSecretsSaysSo() {
        let stage = Stage(ProjectView(model: model, project: project, edit: {}, environment: "dev"))
        stage.pick("prod", from: "dev")
        XCTAssertTrue(stage.has("No secrets in prod"))
    }

    func testAProjectCanBeDeletedAfterConfirming() {
        let stage = Stage(ProjectView(model: model, project: project, edit: {}, environment: "dev"))
        stage.press("Delete…", at: 0)
        XCTAssertTrue(stage.has("All 2 secrets and 0 files in it are deleted on all your Macs."))
        stage.press("Delete Project")
        XCTAssertNil(vault.project(id: project.id))
    }

    // MARK: Secrets

    func testANewSecretIsSavedWithItsProjectAndEnvironment() {
        var closed = false
        let stage = Stage(SecretView(vault: vault, agent: nil, close: { closed = true }, project: project.id, environment: "dev", name: ""))
        XCTAssertFalse(stage.isEnabled("Save"))
        stage.type("NEW_KEY", in: 0); stage.type("made-up-new", in: 1)
        stage.press("Save")
        XCTAssertTrue(closed)
        XCTAssertEqual(try vault.openSecrets(ids: vault.secrets(project: project.id, environment: "dev").filter { $0.name == "NEW_KEY" }.map(\.id), context: .init())["NEW_KEY"], "made-up-new")
    }

    func testASecretWithAnExistingNameSaysItReplacesTheOldValue() {
        let stage = Stage(SecretView(vault: vault, agent: nil, close: {}, project: project.id, environment: "dev", name: ""))
        stage.type("API_KEY", in: 0)
        XCTAssertTrue(stage.has("This replaces the value you saved before."))
    }

    func testASecretNameThatIsNotAllowedIsSaid() {
        let stage = Stage(SecretView(vault: vault, agent: nil, close: {}, project: project.id, environment: "dev", name: ""))
        stage.type("not a name", in: 0); stage.type("made-up-value", in: 1)
        stage.press("Save")
        XCTAssertTrue(stage.has(PassRatError.badSecretName.localizedDescription))
    }

    func testAGeneratedOrLongValueCanBeEntered() {
        let stage = Stage(SecretView(vault: vault, agent: nil, close: {}, project: project.id, environment: "dev", name: "NEW_KEY"))
        stage.press("Generate")
        XCTAssertTrue(stage.isEnabled("Save"))
        stage.press("Several lines, such as a certificate")
        XCTAssertFalse(stage.buttons.contains { $0.words.contains("Generate") }, "the generator is for single lines")
    }

    func testAnAgentsRequestForASecretSaysWhatItIsFor() {
        let stage = Stage(SecretView(vault: vault, agent: "Claude", close: {}, project: project.id, environment: "dev", name: "NEW_KEY"))
        XCTAssertTrue(stage.has("Claude asked for this secret. It will be able to use it, but not see it."))
        XCTAssertTrue(stage.has("Backend")); XCTAssertTrue(stage.has("dev"))
    }

    func testTheEnvironmentFollowsAProjectThatDoesNotHaveIt() throws {
        let other = try vault.addProject(name: "Other", environments: ["qa"])
        let stage = Stage(SecretView(vault: vault, agent: nil, close: {}, project: project.id, environment: "dev", name: ""))
        stage.pick("Other", from: "Backend")
        XCTAssertTrue(stage.has("qa"), "the environment is one the new project has")
        XCTAssertEqual(vault.project(id: other.id)?.environments, ["qa"])
    }

    func testTheSecretCanBeClosedWithoutSaving() {
        var closed = false
        let stage = Stage(SecretView(vault: vault, agent: nil, close: { closed = true }, project: project.id, environment: "dev", name: ""))
        stage.press("Cancel")
        XCTAssertTrue(closed)
    }

    func testAValueIsRevealedWithItsTitle() {
        var closed = false
        let stage = Stage(RevealView(title: "the password", value: "made-up-value", close: { closed = true }))
        XCTAssertTrue(stage.has("The password")); XCTAssertTrue(stage.has("made-up-value")); XCTAssertTrue(stage.has("Closes after 30 seconds."))
        stage.press("Close")
        XCTAssertTrue(closed)
    }

    // MARK: Activity

    func testTheActivityShowsWhatAgentsDidAndCanBeCleared() {
        let stage = Stage(ActivityView(model: model))
        XCTAssertTrue(stage.has("Nothing yet"))
        service.log.add(Activity(agent: "Claude", what: "Ran with API_KEY: echo made-up", project: "Backend", environment: "dev", ok: true))
        service.log.add(Activity(agent: "Claude", what: "Ran with DB_URL: failed", project: "Backend", environment: "dev", ok: false))
        stage.wait { stage.has("Ran with DB_URL: failed") }
        XCTAssertTrue(stage.has("Ran with API_KEY: echo made-up")); XCTAssertTrue(stage.has("Claude · Backend · dev"))
        stage.press("Clear")
        stage.wait { stage.has("Nothing yet") }
        XCTAssertTrue(service.log.all.isEmpty)
    }

    // MARK: What slides out of the window

    func testProjectsAreMadeAndEditedInASheet() throws {
        let stage = Stage(ProjectsView(model: model)); stage.press("New Project…"); let form = try stage.sheet()
        form.type("Site", in: 0); form.close(with: "Save"); XCTAssertEqual(vault.projects.map(\.name).sorted(), ["Backend", "Site"])
        XCTAssertTrue(stage.wait { stage.has("No secrets in dev") }); stage.press("Edit…"); XCTAssertTrue(try stage.sheet().has("Edit project")); try stage.sheet().close(with: "Cancel")
    }

    func testSyncAndPickOpenFromAProject() throws {
        let stage = Stage(ProjectView(model: model, project: project, edit: {})); stage.press("From Logins…"); let pick = try stage.sheet()
        XCTAssertTrue(pick.has("Add saved logins to Backend, dev")); pick.close(with: "Cancel")
        stage.press("Sync to GitHub…"); try stage.sheet().close(with: "Connect…"); XCTAssertEqual(model.section, .github)
    }

    func testSetupLeadsToStorage() {
        model.section = .setup; let stage = Stage(mainView()); stage.press("Share"); XCTAssertEqual(model.section, .storage)
    }

    // MARK: From another device

    func testWhatAnotherDeviceSharedCanBeUsedButNotChanged() throws {
        try fromElsewhere()
        let logins = Stage(LoginsView(model: model)); XCTAssertTrue(logins.has("another device")); XCTAssertTrue(logins.isEnabled("Copy…")); XCTAssertFalse(logins.buttons.contains { $0.words.contains("Delete…") })
        let secrets = Stage(ProjectsView(model: model)); XCTAssertTrue(secrets.has("API_KEY")); XCTAssertTrue(secrets.has("another device"))
        for name in ["Edit…", "Delete…", "Replace…", "Add Secret…"] { XCTAssertFalse(secrets.buttons.contains { $0.words.contains(name) }, name) }
    }

    func testTwoVersionsAndWaitingItemsAreSaid() throws {
        try vault.change { next in
            let login = next.logins[0], secret = next.secrets[0], keys = login.seals
            next.logins.append(SealedLogin(id: UUID().uuidString.lowercased(), site: login.site, username: login.username, savedOn: "Air", savedAt: Date(), seals: [:]))
            next.secrets.append(SealedSecret(id: UUID().uuidString.lowercased(), project: secret.project, environment: secret.environment, name: secret.name, savedOn: "Air", savedAt: Date(), seals: [:]))
            next.exposed.insert(secret.id); XCTAssertFalse(keys.isEmpty)
        }
        model.reload()
        let logins = Stage(LoginsView(model: model)); XCTAssertTrue(logins.has("Two passwords exist.")); XCTAssertTrue(logins.has("Waiting for approval on your other Mac."))
        logins.press("Keep This One…"); XCTAssertTrue(logins.wait { self.vault.list().count == 2 }); XCTAssertTrue(asked.last?.hasSuffix("and drop the other one") ?? false)
        let secrets = Stage(ProjectView(model: model, project: project, edit: {}))
        for text in ["Two values exist.", "Waiting for approval on your other Mac.", "Someone who lost access could read this value."] { XCTAssertTrue(secrets.has(text), text) }
        secrets.press("Keep This One…"); XCTAssertTrue(secrets.wait { self.vault.secrets(project: self.project.id).count == 2 })
    }

    // MARK: What happens after a while

    func testACopiedValueLeavesTheClipboard() {
        hurry(); model.copy("made up") { _ in "blue" }; wait { Surroundings.board.string(forType: .string) == "blue" }
        XCTAssertEqual(copied, [.currentHostOnly], "it never goes to another device"); XCTAssertEqual(waited, [45])
        wait { Surroundings.board.string(forType: .string) == nil }; XCTAssertEqual(model.note, "")
        // Something copied since then stays.
        model.copy("made up") { _ in "blue" }; wait { Surroundings.board.string(forType: .string) == "blue" }
        model.note = "else"; Surroundings.board.clearContents(); Surroundings.board.setString("mine", forType: .string)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3)); XCTAssertEqual(Surroundings.board.string(forType: .string), "mine"); XCTAssertEqual(model.note, "else")
    }

    func testAShownValueClosesByItself() {
        hurry(); var closed = 0; let stage = Stage(RevealView(title: "made up", value: "blue", close: { closed += 1 })); XCTAssertTrue(stage.wait { closed == 1 }); XCTAssertEqual(waited, [30])
    }

    func testASecretThatIsGoneIsSaid() throws {
        let stage = Stage(ProjectView(model: model, project: project, edit: {})), id = try XCTUnwrap(vault.secrets(project: project.id).first?.id)
        try vault.deleteSecret(id: id); stage.press("Show…"); XCTAssertTrue(stage.wait { self.model.note == PassRatError.secretNotFound.localizedDescription })
    }

    func testAPasskeyFromAnotherMacWaitsForApproval() throws {
        _ = try vault.makePasskey(PasskeyAsk(site: "passkey.example", challenge: "bWFkZS11cA", account: "YWNjb3VudA", username: "rat@example.com"), page: "https://passkey.example/login")
        try vault.change { $0.passkeys = $0.allPasskeys.map { var key = $0; key.seals = [:]; return key } }; model.reload()
        XCTAssertTrue(Stage(LoginsView(model: model)).has("Waiting for approval on your other Mac."))
    }
}
