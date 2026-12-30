import LocalAuthentication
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

    /// A CSV of passwords: the one already in PassRat is kept unless the person chooses to replace it.
    func testLoginsFromACsvFileKeepWhatIsAlreadyThere() throws {
        let stage = Stage(ImportView(model: model))
        picks = [try file("logins.csv", "url,username,password,notes\nhttps://mail.example,rat@example.com,made-up-mail,kept\nmail2.example,new-rat,made-up-new,\nhttps://nopass.example,someone,,\n")]
        stage.press("Choose Files…")
        XCTAssertTrue(stage.has("2 logins: rat@example.com on https://mail.example, new-rat on https://mail2.example"))
        XCTAssertTrue(stage.has("1 already in PassRat")); XCTAssertTrue(stage.has("1 to check"))
        XCTAssertTrue(stage.has("PassRat has no place for these columns, so they stay only in the file: notes."))
        stage.press("Import")
        XCTAssertTrue(stage.has("Imported 1 logins. Kept yours for 1, so the values in the file were not used."))
        XCTAssertTrue(stage.has("Not everything was imported"))
        XCTAssertEqual(vault.list().filter { $0.username == "new-rat" }.count, 1)
        let mail = try XCTUnwrap(vault.list().first { $0.username == "rat@example.com" })
        XCTAssertEqual(try vault.openPassword(id: mail.id, context: LAContext()).password, "pw-1", "the password already there is kept")
    }

    func testReplaceTakesTheLoginsFromTheFile() throws {
        let stage = Stage(ImportView(model: model))
        picks = [try file("replace.csv", "url,username,password\nhttps://mail.example,rat@example.com,made-up-mail\n")]
        stage.press("Choose Files…"); stage.press("Replace"); stage.press("Import")
        XCTAssertTrue(stage.has("Imported 1 logins.")); XCTAssertFalse(stage.has("Kept yours"))
        let mail = try XCTUnwrap(vault.list().first { $0.username == "rat@example.com" && $0.site == "https://mail.example" && !$0.received })
        XCTAssertEqual(try vault.openPassword(id: mail.id, context: LAContext()).password, "made-up-mail")
    }

    /// The import is of a project that isn't there yet, so it is made.
    func testNewProjectIsMadeOnImport() throws {
        let stage = Stage(ImportView(model: model))
        picks = [try file("Gone.dev.env", "A_KEY=made-up\n")]
        stage.press("Choose Files…"); XCTAssertTrue(stage.has("1 secrets: A_KEY"))
        XCTAssertFalse(stage.has("already in PassRat"), "nothing is there to keep")
        stage.press("Import"); XCTAssertTrue(stage.has("Imported 1 secrets in Gone, dev."))
        XCTAssertTrue(vault.projects.contains { $0.name == "Gone" })
        XCTAssertEqual(vault.secrets(project: try XCTUnwrap(vault.projects.first { $0.name == "Gone" }).id, environment: "dev").map(\.name), ["A_KEY"])
        // Then the file is still there, so the delete can fail when it has gone.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("Gone.dev.env"))
        stage.press("Delete Export File…"); stage.press("Delete File")
        XCTAssertTrue(stage.has("The file could not be deleted. Delete it in Finder."))
    }

    /// The vault can't be written, so nothing is imported, and the box says why.
    func testLoginsAreNotImportedWhenTheVaultCannotBeWritten() throws {
        let stage = Stage(ImportView(model: model))
        picks = [try file("more.csv", "url,username,password\nhttps://more.example,rat3,made-up-3\n")]
        stage.press("Choose Files…")
        try FileManager.default.removeItem(at: dir)
        stage.press("Import")
        XCTAssertFalse(stage.has("Imported")); XCTAssertEqual(vault.list().count, 2)
    }

    /// Something PassRat can't read is said, with the line, and nothing from the file shows.
    func testAFileThatCannotBeReadSaysWhy() throws {
        let stage = Stage(ImportView(model: model))
        picks = [try file("odd.env", "hunter2 made-up\n")]
        stage.press("Choose Files…")
        XCTAssertTrue(stage.has("Line 1 isn't in a format PassRat knows, so nothing was read from the file.")); XCTAssertFalse(stage.has("hunter2"))
        XCTAssertFalse(stage.buttons.contains { $0.words.contains("Import") }, "nothing to import")
        stage.press("Close"); XCTAssertFalse(stage.has("odd.env"))
    }


    func testFilesCanBeDroppedOnTheWindow() throws {
        let file = dir.appendingPathComponent("dropped.csv"); try Data("a".utf8).write(to: file); var read: [URL] = []
        XCTAssertTrue(try ImportView.open([XCTUnwrap(NSItemProvider(contentsOf: file)), NSItemProvider(object: "just text" as NSString)]) { read += $0 }); wait { read.count == 1 }
        XCTAssertEqual(read[0].lastPathComponent, "dropped.csv"); XCTAssertTrue(ImportView(model: model).drop([]))
    }
}
