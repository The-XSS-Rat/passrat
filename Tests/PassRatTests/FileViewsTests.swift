import XCTest
@testable import PassRat
@testable import PassRatCore

final class FileViewsTests: AppCase {
    private let certificate = Data(repeating: 7, count: 40_000)
    private func saved() throws { _ = try vault.addFile(certificate, name: "certificate.p12", project: project.id) }
    private func stored() throws -> StoredFile { try XCTUnwrap(vault.files(project: project.id).first) }
    private func names() -> [String] { vault.files(project: project.id).map(\.name).sorted() }
    private let note = "Saved. The original stays where it was, so delete it there if you don't want an open copy."

    func testAnEmptyProjectSaysThereAreNoFilesYet() throws {
        let empty = try vault.addProject(name: "Empty")
        let stage = Stage(FilesView(model: model, project: empty))
        XCTAssertTrue(stage.has("No files yet")); XCTAssertTrue(stage.has("Certificates, recovery codes and other files that should stay private."))
        XCTAssertTrue(stage.has("Up to 45 MB each. Agents can't use files."))
    }

    func testSavedFileIsListedWithItsSize() throws {
        try saved()
        let stage = Stage(FilesView(model: model, project: project))
        XCTAssertTrue(stage.has("certificate.p12")); XCTAssertTrue(stage.has(Int64(certificate.count).formatted(.byteCount(style: .file))))
        XCTAssertTrue(stage.has("saved ")); XCTAssertTrue(stage.buttons.contains { $0.words.contains("Save As…") && $0.isEnabled })
        XCTAssertFalse(stage.has("No files yet"))
    }

    /// A file whose content isn't on this Mac can't be opened or sent until it arrives.
    func testFileWhoseContentIsMissingSaysItIsOnItsWay() throws {
        try saved()
        try FileManager.default.removeItem(at: vault.contentURL(try stored().id))
        let stage = Stage(FilesView(model: model, project: project))
        XCTAssertTrue(stage.has("The content is still on its way from your other Mac."))
        XCTAssertFalse(stage.buttons.contains { $0.words.contains("Save As…") }); XCTAssertFalse(stage.buttons.contains { $0.words.contains("Send Once…") })
    }

    func testSaveAsWritesAnOpenCopyOnlyAfterApproval() throws {
        try saved()
        let stage = Stage(FilesView(model: model, project: project))
        let to = dir.appendingPathComponent("copy.p12")
        picks = []; stage.press("Save As…"); XCTAssertEqual(asked, []); XCTAssertFalse(FileManager.default.fileExists(atPath: to.path), "cancelled panel saves nothing")
        picks = [to]; stage.press("Save As…")
        XCTAssertEqual(asked, ["save an open copy of certificate.p12"])
        XCTAssertEqual(try Data(contentsOf: to), certificate)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: to.path)[.posixPermissions] as? Int, 0o600)
    }

    func testSaveAsWithoutApprovalWritesNothing() throws {
        try saved()
        let stage = Stage(FilesView(model: model, project: project))
        let to = dir.appendingPathComponent("refused.p12")
        approves = false; picks = [to]; stage.press("Save As…")
        XCTAssertTrue(stage.wait { model.note == PassRatError.notApproved.localizedDescription })
        XCTAssertEqual(asked, ["save an open copy of certificate.p12"]); XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
    }

    func testSendOnceHandsOverTheStoredFile() throws {
        try saved()
        var sent: LinkSource?
        model.sendOnce = { sent = $0 }
        Stage(FilesView(model: model, project: project)).press("Send Once…")
        guard case .stored(let file)? = sent else { return XCTFail("nothing was sent") }
        XCTAssertEqual(file.name, "certificate.p12")
    }

    func testDeleteAsksFirstAndCancelKeepsTheFile() throws {
        try saved()
        let stage = Stage(FilesView(model: model, project: project))
        stage.press("Delete…")
        XCTAssertTrue(stage.has("Delete this file?")); XCTAssertTrue(stage.has("certificate.p12 in Backend, on all your Macs. This can't be undone."))
        stage.press("Cancel"); XCTAssertEqual(names(), ["certificate.p12"])
        stage.press("Delete…"); stage.press("Delete")
        XCTAssertEqual(names(), [])
    }

    func testAddFileSavesEachPickedFile() throws {
        let notes = dir.appendingPathComponent("notes.txt"), key = dir.appendingPathComponent("key.pem")
        try Data("made-up notes".utf8).write(to: notes); try Data("made-up key".utf8).write(to: key)
        let stage = Stage(FilesView(model: model, project: project))
        picks = [notes, key]; stage.press("Add File…")
        XCTAssertEqual(names(), ["key.pem", "notes.txt"]); XCTAssertEqual(model.note, note)
    }

    func testCancellingTheAddPanelAddsNothing() {
        let stage = Stage(FilesView(model: model, project: project))
        picks = []; stage.press("Add File…")
        XCTAssertEqual(names(), []); XCTAssertEqual(model.note, "")
    }

    /// Same name asks first; "Cancel" keeps the saved one, and "Replace" takes the new one.
    func testSameNameAsksBeforeReplacing() throws {
        try saved()
        let new = dir.appendingPathComponent("certificate.p12")
        try Data("made-up-new".utf8).write(to: new)
        let stage = Stage(FilesView(model: model, project: project))
        picks = [new]; confirms = false; stage.press("Add File…")
        XCTAssertEqual(alerts, ["Replace certificate.p12?"]); XCTAssertEqual(try stored().size, certificate.count)
        confirms = true; stage.press("Add File…")
        XCTAssertEqual(alerts, ["Replace certificate.p12?", "Replace certificate.p12?"])
        XCTAssertEqual(names(), ["certificate.p12"]); XCTAssertEqual(try stored().size, Data("made-up-new".utf8).count)
    }

    func testFileOverTheLimitIsRefusedAndSaysSo() throws {
        let big = dir.appendingPathComponent("huge.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: Data(count: Vault.largestFile + 1)))
        let stage = Stage(FilesView(model: model, project: project))
        picks = [big]; stage.press("Add File…")
        XCTAssertEqual(model.note, PassRatError.fileTooLarge.localizedDescription); XCTAssertEqual(names(), [])
    }

    func testFilesThatCameFromAnotherMac() throws {
        try saved()
        try vault.change { next in
            var other = next.allFiles[0]; other.seals = [:]; next.exposed.insert(other.id)
            next.files = next.allFiles + [SealedFile(id: UUID().uuidString.lowercased(), project: other.project, name: other.name, size: other.size, hash: other.hash, savedOn: "Air", savedAt: Date(), seals: [:])]
        }
        let stage = Stage(FilesView(model: model, project: project))
        for text in ["Two files have this name.", "Waiting for approval on your other Mac.", "Someone who lost access could open this file."] { XCTAssertTrue(stage.has(text), text) }
    }
}
