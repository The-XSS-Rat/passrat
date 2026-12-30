import LocalAuthentication
import XCTest
@testable import PassRat
@testable import PassRatCore

final class ViewsTests: AppCase {
    private let phrase = "made-up-passphrase-1"

    /// Runs withApproval and waits for its answer on the main thread.
    private func approve(_ approved: Bool, _ work: @escaping (LAContext) throws -> Void) -> String? {
        approves = approved
        var answer: String?, reported = false
        withApproval("make a change", work) { answer = $0; reported = true }
        XCTAssertTrue(wait { reported })
        return answer
    }

    func testApprovedWorkIsDoneWithoutAProblem() {
        var ran = false
        XCTAssertNil(approve(true) { _ in ran = true })
        XCTAssertTrue(ran)
    }

    func testRefusedWorkIsNotDone() {
        var ran = false
        XCTAssertEqual(approve(false) { _ in ran = true }, PassRatError.notApproved.localizedDescription)
        XCTAssertFalse(ran)
    }

    /// Each kind of failure is said in words, and a failure nobody expected is said generally.
    func testFailuresAreSaidInWords() {
        XCTAssertEqual(approve(true) { _ in throw PassRatError.notFound }, PassRatError.notFound.localizedDescription)
        XCTAssertEqual(approve(true) { _ in throw StoreProblem.noKey }, StoreProblem.noKey.localizedDescription)
        XCTAssertEqual(approve(true) { _ in throw CocoaError(.fileWriteUnknown) }, "That did not work. Nothing was changed on this Mac.")
    }

    func testNoticeShowsItsTextAndCloses() {
        var closes = 0
        let stage = Stage(NoticeView(title: "Update ready", text: "Restart PassRat to get the new version.", close: { closes += 1 }))
        XCTAssertTrue(stage.has("Update ready")); XCTAssertTrue(stage.has("Restart PassRat to get the new version."))
        stage.press("OK")
        XCTAssertEqual(closes, 1)
    }

    // MARK: Entry

    func testSavesALoginForAWebsite() throws {
        var closes = 0
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: { closes += 1 }, site: "", username: ""))
        stage.type("mail2.example", in: 0); stage.type("rat2", in: 1); stage.type("made-up-pw-2", in: 2)
        XCTAssertTrue(stage.has("Will only ever be filled on https://mail2.example"))
        stage.press("Save")
        XCTAssertEqual(closes, 1)
        let saved = try XCTUnwrap(vault.list().first { $0.site == "https://mail2.example" })
        XCTAssertEqual(saved.username, "rat2"); XCTAssertEqual(try vault.openPassword(id: saved.id, context: LAContext()).password, "made-up-pw-2")
    }

    func testCancelSavesNothing() {
        var closes = 0
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: { closes += 1 }, site: "https://cancel.example", username: "rat"))
        stage.type("made-up-cancel", in: 2); stage.press("Cancel")
        XCTAssertEqual(closes, 1); XCTAssertEqual(vault.list().count, 2)
    }

    /// Claude's window asks twice, so a typo can't be saved.
    func testClaudeTypesThePasswordTwice() {
        let stage = Stage(EntryView(vault: vault, fromClaude: true, close: {}, site: "https://a.example", username: "rat"))
        XCTAssertTrue(stage.has("Claude asked for this login."))
        stage.type("made-up-a", in: 2); stage.type("made-up-b", in: 3)
        XCTAssertTrue(stage.has("The two passwords are not the same.")); XCTAssertFalse(stage.isEnabled("Save"))
        stage.type("made-up-a", in: 3)
        XCTAssertFalse(stage.has("The two passwords are not the same.")); XCTAssertTrue(stage.isEnabled("Save"))
    }

    func testSomethingElseIsSavedByItsName() throws {
        var closes = 0
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: { closes += 1 }, site: "", username: ""))
        stage.press("Something else")
        stage.type("Home Wi-Fi", in: 0); stage.type("made-up-wifi", in: 2)
        XCTAssertTrue(stage.has("Saved as Home Wi-Fi.")); XCTAssertTrue(stage.has("Never filled on a page."))
        stage.press("Save")
        XCTAssertEqual(closes, 1)
        let saved = try XCTUnwrap(vault.list().first { $0.title == "Home Wi-Fi" })
        XCTAssertFalse(saved.hasSite); XCTAssertEqual(try vault.openPassword(id: saved.id, context: LAContext()).password, "made-up-wifi")
    }

    /// "me@example.com github.com" in the site box is split into the username and the site.
    func testUsernameAndSiteOnOneLineAreSplit() throws {
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: {}, site: "", username: ""))
        stage.type("me@example.com github.com", in: 0); stage.type("made-up-gh", in: 2)
        // Leaving the box splits the line into the username and the site.
        XCTAssertTrue(stage.wait { stage.fields[1].stringValue == "me@example.com" }); XCTAssertEqual(stage.fields[0].stringValue, "https://github.com")
        stage.press("Save")
        let saved = try XCTUnwrap(vault.list().first { $0.site == "https://github.com" })
        XCTAssertEqual(saved.username, "me@example.com")
    }

    /// A name with an address in front, such as "me@example.com Home Wi-Fi", is saved as a name with that username.
    func testNameWithAnAddressInFrontIsSavedAsAName() throws {
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: {}, site: "", username: ""))
        stage.type("me@example.com Home Wi-Fi", in: 0); stage.type("made-up-wifi-2", in: 2)
        stage.press("Save")
        let saved = try XCTUnwrap(vault.list().first { $0.title == "Home Wi-Fi" })
        XCTAssertFalse(saved.hasSite); XCTAssertEqual(saved.username, "me@example.com")
    }

    func testLookAlikeSiteIsWarned() {
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: {}, site: "https://xn--bcher-kva.example", username: "rat"))
        XCTAssertTrue(stage.has("This address uses look-alike or foreign letters. Make sure it is the real site."))
    }

    func testReplacingAnExistingLoginIsSaid() {
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: {}, site: "https://mail.example", username: "rat@example.com"))
        XCTAssertTrue(stage.has("This replaces the password you saved before."))
    }

    func testBadSiteKeepsSaveOff() {
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: {}, site: "https://mail.example", username: "rat"))
        stage.type("not a site", in: 0)
        XCTAssertTrue(stage.has(PassRatError.badSite.localizedDescription)); XCTAssertFalse(stage.isEnabled("Save"))
    }

    func testUnusableUsernameIsRefusedWhenSaving() {
        var closes = 0
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: { closes += 1 }, site: "https://plain.example", username: ""))
        stage.type("bad\u{202E}user", in: 1); stage.type("made-up-plain", in: 2); stage.press("Save")
        XCTAssertTrue(stage.has(PassRatError.badUsername.localizedDescription))
        XCTAssertEqual(closes, 0); XCTAssertEqual(vault.list().count, 2)
    }

    func testGeneratedPasswordIsSaved() throws {
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: {}, site: "https://gen.example", username: "rat"))
        stage.press("Generate")
        XCTAssertTrue(stage.has("24 random characters are filled in."))
        stage.press("Save")
        let saved = try XCTUnwrap(vault.list().first { $0.site == "https://gen.example" })
        XCTAssertEqual(try vault.openPassword(id: saved.id, context: LAContext()).password.count, 24)
    }

    func testEyeShowsWhatIsTypedUntilHidden() {
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: {}, site: "https://eye.example", username: "rat"))
        stage.type("made-up-eye", in: 2)
        stage.press("Show password")
        XCTAssertTrue(stage.has("made-up-eye"))
        stage.press("Hide password")
        XCTAssertTrue(stage.buttons.contains { $0.words.contains("Show password") })
    }

    // MARK: Backup

    func testBackupNeedsALongPassphraseTypedTwice() {
        let stage = Stage(BackupView(vault: vault, restoring: false, close: {}))
        stage.type("short", in: 0); stage.type("short", in: 1); XCTAssertFalse(stage.isEnabled("Save Backup…"))
        stage.type(phrase, in: 0); stage.type(phrase + "x", in: 1); XCTAssertFalse(stage.isEnabled("Save Backup…"), "the two must match")
        stage.type(phrase, in: 1); XCTAssertTrue(stage.isEnabled("Save Backup…"))
    }

    func testBackupHoldsEverythingUnderThePassphrase() throws {
        let url = dir.appendingPathComponent("PassRat backup.passrat")
        picks = [url]
        let stage = Stage(BackupView(vault: vault, restoring: false, close: {}))
        stage.type(phrase, in: 0); stage.type(phrase, in: 1)
        stage.press("Save Backup…")
        XCTAssertTrue(stage.wait { stage.has("Backup saved.") })
        XCTAssertEqual(stage.fields.map(\.stringValue), ["", ""], "the passphrase is cleared")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("rat@example.com"), "encrypted")
        let other = dir.appendingPathComponent("other"); try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let fresh = try Vault(directory: other, key: SoftKey(), name: "Other")
        _ = try Backup.restore(Data(contentsOf: url), passphrase: phrase, into: fresh)
        XCTAssertEqual(fresh.list().count, 2); XCTAssertEqual(fresh.projects.map(\.name), ["Backend"])
        XCTAssertEqual(fresh.secrets(project: fresh.projects[0].id, environment: "dev").count, 2)
    }

    func testFilesAreLeftOutWhenUnchecked() throws {
        try vault.addFile(Data(repeating: 1, count: 1000), name: "f.bin", project: project.id)
        let url = dir.appendingPathComponent("no-files.passrat"); picks = [url]
        let stage = Stage(BackupView(vault: vault, restoring: false, close: {}))
        stage.buttons.first { $0.words.first?.hasPrefix("Include files") == true }?.press(); stage.settle()
        stage.type(phrase, in: 0); stage.type(phrase, in: 1)
        stage.press("Save Backup…"); XCTAssertTrue(stage.wait { stage.has("Backup saved.") })
        let other = dir.appendingPathComponent("other-files"); try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let fresh = try Vault(directory: other, key: SoftKey(), name: "Other")
        _ = try Backup.restore(Data(contentsOf: url), passphrase: phrase, into: fresh)
        XCTAssertEqual(fresh.projects.flatMap { fresh.files(project: $0.id) }.count, 0)
    }

    func testRestoringAddsOnlyWhatIsMissing() throws {
        let url = dir.appendingPathComponent("old.passrat")
        try Backup.export(vault, passphrase: phrase, files: false, context: LAContext()).write(to: url)
        picks = [url]
        let stage = Stage(BackupView(vault: vault, restoring: true, close: {}))
        stage.type(phrase, in: 0); stage.press("Choose Backup…")
        XCTAssertTrue(stage.wait { stage.has("Already there:") })
        XCTAssertTrue(stage.has("Added 0. Already there:"))
        XCTAssertEqual(vault.list().count, 2)
    }

    func testWrongPassphraseChangesNothing() throws {
        let url = dir.appendingPathComponent("wrong.passrat")
        try Backup.export(vault, passphrase: phrase, files: false, context: LAContext()).write(to: url)
        picks = [url]
        let stage = Stage(BackupView(vault: vault, restoring: true, close: {}))
        stage.type("made-up-wrong-phrase", in: 0); stage.press("Choose Backup…")
        XCTAssertTrue(stage.wait { stage.has(PassRatError.wrongPassphrase.localizedDescription) })
        XCTAssertEqual(vault.list().count, 2)
    }

    func testBackupThatCannotBeWrittenSaysSo() {
        picks = [dir.appendingPathComponent("no such folder").appendingPathComponent("x.passrat")]
        let stage = Stage(BackupView(vault: vault, restoring: false, close: {}))
        stage.type(phrase, in: 0); stage.type(phrase, in: 1); stage.press("Save Backup…")
        XCTAssertTrue(stage.wait { stage.has("That did not work, or it was not approved.") })
    }

    func testCancelledPanelDoesNothing() {
        picks = []
        let stage = Stage(BackupView(vault: vault, restoring: false, close: {}))
        stage.type(phrase, in: 0); stage.type(phrase, in: 1); stage.press("Save Backup…")
        stage.settle(0.2)
        XCTAssertFalse(stage.has("Backup saved.")); XCTAssertFalse(stage.has("did not work"))
    }

    /// Typing goes on at the end, and macOS doesn't change what is typed.
    func testPasswordBoxLeavesTheTextAlone() {
        let box = NSTextView(); box.string = "made-up"; box.isAutomaticQuoteSubstitutionEnabled = true; box.isAutomaticDashSubstitutionEnabled = true; box.setSelectedRange(NSRange(location: 0, length: 7)); editor = box
        let stage = Stage(EntryView(vault: vault, fromClaude: false, close: {}, site: "https://eye.example", username: "rat")); stage.type("made-up", in: 2); stage.press("Show password")
        wait { box.selectedRange() == NSRange(location: 7, length: 0) }; XCTAssertFalse(box.isAutomaticQuoteSubstitutionEnabled); XCTAssertFalse(box.isAutomaticDashSubstitutionEnabled)
    }
}
