import XCTest
@testable import PassRat
@testable import PassRatCore

final class ImportAskTests: AppCase {
    private var found: [ImportAsk.Item] { [.init(id: 0, name: "NEW_ONE", place: "~/notes/a.env, NEW_ONE", value: "made-up-1"), .init(id: 1, name: "NEW_TWO", place: "~/notes/b.json, two", value: "made-up-22"), .init(id: 2, name: "NO_VALUE", place: "~/x.yaml, after “<token>”", value: nil)] }

    private func view(_ items: [ImportAsk.Item], closes: @escaping () -> Void) -> Stage {
        Stage(ImportAskView(ask: ImportAsk(agent: "Claude", project: project, environment: "dev", items: items), vault: vault, log: service.log, unlock: service.unlock, close: closes))
    }

    /// A choice is one box whose words start with its name, followed by where it was found and how long the value is.
    private func toggle(_ stage: Stage, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let box = stage.buttons.first(where: { $0.words.first?.hasPrefix(name + ",") == true }) else { return XCTFail("no choice \(name)", file: file, line: line) }
        box.press(); stage.settle()
    }

    func testOnlyTheChosenValuesAreSaved() throws {
        var closes = 0
        let stage = view(found) { closes += 1 }
        XCTAssertTrue(stage.has("Claude found secrets for Backend, dev")); XCTAssertTrue(stage.has("It didn't send the values to Claude"))
        XCTAssertTrue(stage.has("No value found there. Ask Claude to look again.")); XCTAssertFalse(stage.isEnabled("NO_VALUE"), "nothing to import there")
        XCTAssertFalse(stage.has("made-up-22"), "values never show")
        toggle(stage, "NEW_TWO"); stage.press("Import…")
        XCTAssertTrue(stage.wait { closes == 1 })
        XCTAssertEqual(asked, ["import NEW_ONE into Backend, dev"])
        XCTAssertEqual(vault.secrets(project: project.id, environment: "dev").map(\.name).sorted(), ["API_KEY", "DB_URL", "NEW_ONE"])
        let one = try XCTUnwrap(vault.secrets(project: project.id, environment: "dev").first { $0.name == "NEW_ONE" })
        XCTAssertEqual(try vault.openSecrets(ids: [one.id], context: .init())["NEW_ONE"], "made-up-1")
        XCTAssertEqual(service.log.all.last?.what, "Imported NEW_ONE")
    }

    /// The button says how many are chosen, and cannot import none.
    func testChoosingCountsAndNothingChosenCannotImport() {
        var closes = 0
        let stage = view(found) { closes += 1 }
        XCTAssertTrue(stage.isEnabled("Import 2…"))
        toggle(stage, "NEW_ONE"); XCTAssertTrue(stage.isEnabled("Import…"))
        toggle(stage, "NEW_ONE"); XCTAssertTrue(stage.isEnabled("Import 2…"))
        toggle(stage, "NEW_ONE"); toggle(stage, "NEW_TWO"); XCTAssertFalse(stage.isEnabled("Import 0…"), "nothing chosen, nothing to import")
        stage.press("Don't Import")
        XCTAssertEqual(closes, 1); XCTAssertEqual(vault.secrets(project: project.id, environment: "dev").count, 2)
    }

    func testDecliningTouchIDSavesNothing() {
        var closes = 0
        approves = false
        let stage = view(found) { closes += 1 }
        stage.press("Import 2…")
        XCTAssertTrue(stage.wait { stage.has(PassRatError.notApproved.localizedDescription) })
        XCTAssertEqual(closes, 0); XCTAssertEqual(vault.secrets(project: project.id, environment: "dev").count, 2)
    }

    /// A secret that appears while the list is open is never replaced, and the whole import waits.
    func testASecretAddedMeanwhileIsNotReplaced() throws {
        var closes = 0
        let stage = view(found) { closes += 1 }
        try vault.saveSecrets([.init(name: "NEW_ONE", value: "other-made-up")], project: project.id, environment: "dev")
        stage.press("Import 2…")
        XCTAssertTrue(stage.wait { stage.has(PassRatError.secretExists.localizedDescription) })
        XCTAssertEqual(closes, 0)
        XCTAssertEqual(vault.secrets(project: project.id, environment: "dev").map(\.name).sorted(), ["API_KEY", "DB_URL", "NEW_ONE"])
        XCTAssertEqual(try vault.openSecrets(ids: vault.secrets(project: project.id, environment: "dev").filter { $0.name == "NEW_ONE" }.map(\.id), context: .init())["NEW_ONE"], "other-made-up")
    }
}
