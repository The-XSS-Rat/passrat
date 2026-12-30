import XCTest
@testable import PassRat
@testable import PassRatCore

final class ImportViewTests: AppCase {
    private func file(_ name: String, _ text: String) throws -> URL { let url = dir.appendingPathComponent(name); try Data(text.utf8).write(to: url); return url }

    func testSecretsFromAFile() throws {
        let stage = Stage(ImportView(model: model))
        stage.press("How to export from Keysquid"); XCTAssertTrue(stage.has("keysquid export"))
        let env = try file("Backend.dev.env", "API_KEY=other-made-up\nNEW_ONE=new-made-up\n1BAD=x\n")
        picks = [env, dir.appendingPathComponent("missing.env")]
        stage.press("Choose Files…")
        XCTAssertTrue(stage.has("2 secrets: API_KEY, NEW_ONE")); XCTAssertTrue(stage.has("can't read that file")); XCTAssertFalse(stage.has("other-made-up"), "values never show")
        stage.press("1 to check"); XCTAssertTrue(stage.has("1BAD"))
        stage.type("a b", in: 1); stage.press("Import"); XCTAssertTrue(stage.has(PassRatError.badEnvironment.localizedDescription))
        stage.type("dev", in: 1); stage.press("Import")
        XCTAssertTrue(stage.has("Imported 1 secrets in Backend, dev. Kept yours for 1")); XCTAssertTrue(stage.has("Not everything was imported"))
        let made = vault.secrets(project: project.id, environment: "dev"); XCTAssertEqual(made.map(\.name).sorted(), ["API_KEY", "DB_URL", "NEW_ONE"])
        XCTAssertEqual(try vault.openSecrets(ids: made.map(\.id), context: .init())["API_KEY"], "made-up-value")
        // Deleting asks first.
        stage.press("Delete Export File…"); stage.press("Cancel"); XCTAssertTrue(FileManager.default.fileExists(atPath: env.path))
        stage.press("Delete Export File…"); stage.press("Delete File"); XCTAssertFalse(FileManager.default.fileExists(atPath: env.path)); XCTAssertTrue(stage.has("The export file is deleted."))
        stage.press("Close"); stage.press("Close"); XCTAssertFalse(stage.has("missing.env"))
    }
}
